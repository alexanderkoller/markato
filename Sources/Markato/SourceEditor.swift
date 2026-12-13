import AppKit
import MarkdownCore

private extension NSAttributedString.Key {
    static let markatoCommentBorderColor=NSAttributedString.Key("MarkatoCommentBorderColor")
}

/// Draw comment emphasis as part of TextKit's normal background pass. Each
/// wrapped line gets its own inset border, matching CSS box-decoration-break
/// without relying on a view-level post-draw overlay that can leave stale or
/// clipped pixels when layout changes.
private final class SourceCommentLayoutManager:NSLayoutManager {
    override func drawBackground(forGlyphRange glyphsToShow:NSRange,at origin:NSPoint) {
        super.drawBackground(forGlyphRange:glyphsToShow,at:origin)
        guard glyphsToShow.length>0,
              let container=textContainer(forGlyphAt:glyphsToShow.location,effectiveRange:nil)
        else{return}
        let visibleCharacters=characterRange(forGlyphRange:glyphsToShow,actualGlyphRange:nil)
        var cursor=visibleCharacters.location
        while cursor<NSMaxRange(visibleCharacters) {
            var effective=NSRange()
            let value=temporaryAttribute(.markatoCommentBorderColor,
                atCharacterIndex:cursor,effectiveRange:&effective)
            let clipped=NSIntersectionRange(visibleCharacters,effective)
            let advance=max(cursor+1,NSMaxRange(clipped))
            defer {cursor=advance}
            guard let color=value as? NSColor,clipped.length>0 else{continue}
            let borderedGlyphs=glyphRange(forCharacterRange:clipped,actualCharacterRange:nil)
            enumerateLineFragments(forGlyphRange:borderedGlyphs) { [weak self] _,_,lineContainer,lineGlyphs,_ in
                guard let self,lineContainer===container else{return}
                let segment=NSIntersectionRange(borderedGlyphs,lineGlyphs)
                guard segment.length>0 else{return}
                var rect=self.boundingRect(forGlyphRange:segment,in:lineContainer)
                    .offsetBy(dx:origin.x,dy:origin.y)
                // Stroke inward so neither the text view nor a dirty-rect clip
                // can shave off the top, bottom, or side of the frame.
                rect=rect.insetBy(dx:0.5,dy:0.5)
                guard rect.width>1,rect.height>1 else{return}
                let path=NSBezierPath(roundedRect:rect,xRadius:2,yRadius:2)
                path.lineWidth=1;color.setStroke();path.stroke()
            }
        }
    }
}

/// Opt-in geometry-only trace for reproducing AppKit resize event order.
/// Enable with `defaults write de.akoller.markato ResizeTraceEnabled -bool YES`.
@MainActor enum ResizeTrace {
    private static let file:FileHandle? = {
        guard UserDefaults.standard.bool(forKey:"ResizeTraceEnabled") else{return nil}
        let path="/private/tmp/markato-resize.log"
        FileManager.default.createFile(atPath:path,contents:Data(),attributes:nil)
        return try? FileHandle(forWritingTo:URL(fileURLWithPath:path))
    }()
    static func record(_ event:String,_ state:String="") {
        guard let file else{return}
        let line="\(ProcessInfo.processInfo.systemUptime) \(event) \(state)\n"
        try? file.write(contentsOf:Data(line.utf8))
    }
}

final class FlippedView:NSView {override var isFlipped:Bool {true}}
enum PreviewResizeAnchor {
    case top
    case block(id:String,displacement:CGFloat)
}
/// The two panes share one resize transaction. Anchors are captured once;
/// geometry callbacks may update origins, while mouse-up only ends the drag.
@MainActor final class ViewportResizeSession {
    private enum Phase {case dragging,settling,ended}
    let sourceOffset:Int
    let sourceDisplacement:CGFloat
    let previewAnchor:PreviewResizeAnchor
    var sourceOrigin:CGFloat
    private var phase:Phase = .dragging
    var isDragging:Bool {phase == .dragging}
    var protectsViewport:Bool {phase != .ended}
    init(sourceOffset:Int,sourceDisplacement:CGFloat,sourceOrigin:CGFloat,
         previewAnchor:PreviewResizeAnchor) {
        self.sourceOffset=sourceOffset;self.sourceDisplacement=sourceDisplacement
        self.sourceOrigin=sourceOrigin
        self.previewAnchor=previewAnchor
    }
    func finishDragging() {if phase == .dragging {phase = .settling}}
    func end() {phase = .ended}
}
private final class SourceScrollView:NSScrollView {
    override class var isCompatibleWithResponsiveScrolling:Bool {true}
    var consumeScroll:((NSEvent)->Bool)?
    var userWillScroll:(()->Void)?
    override func scrollWheel(with event:NSEvent) {
        userWillScroll?()
        if consumeScroll?(event) != true {super.scrollWheel(with:event)}
    }
}
private final class SourceScroller:NSScroller {
    var userWillScroll:(()->Void)?
    override func mouseDown(with event:NSEvent) {
        userWillScroll?()
        super.mouseDown(with:event)
    }
}
private final class SourceClipView:NSClipView {
    var resizeSession:ViewportResizeSession?
    override func setBoundsOrigin(_ newOrigin:NSPoint) {
        var origin=newOrigin
        // The source wraps to the clip width; horizontal scrolling is never
        // meaningful, even while AppKit retile centers a stale document width.
        origin.x=0
        if let session=resizeSession,session.protectsViewport {origin.y=session.sourceOrigin}
        if abs(newOrigin.y-bounds.minY)>0.1 || abs(newOrigin.x-bounds.minX)>0.1 {
            ResizeTrace.record("clip.setBoundsOrigin", "old=\(bounds.origin) proposed=\(newOrigin) applied=\(origin) pin=\(resizeSession?.protectsViewport == true)")
        }
        super.setBoundsOrigin(origin)
    }
    override func constrainBoundsRect(_ proposedBounds:NSRect)->NSRect {
        var constrained=super.constrainBoundsRect(proposedBounds)
        constrained.origin.x=0
        if let session=resizeSession,session.protectsViewport {constrained.origin.y=session.sourceOrigin}
        return constrained
    }
}
final class SourceTextView:NSTextView {
    weak var owner:SourceEditor?
    private var commentTrackingArea:NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let commentTrackingArea {removeTrackingArea(commentTrackingArea)}
        let area=NSTrackingArea(rect:.zero,
            options:[.mouseMoved,.mouseEnteredAndExited,.activeInKeyWindow,.inVisibleRect],
            owner:self,userInfo:nil)
        addTrackingArea(area);commentTrackingArea=area
    }
    override func mouseMoved(with event:NSEvent) {
        owner?.commentHoverChanged?(owner?.commentOffset(at:convert(event.locationInWindow,from:nil)))
        super.mouseMoved(with:event)
    }
    override func mouseExited(with event:NSEvent) {
        owner?.commentHoverChanged?(nil);super.mouseExited(with:event)
    }
    override func mouseDown(with event:NSEvent) {
        owner?.sourceClicked?()
        owner?.prepareForUserInteraction()
        super.mouseDown(with:event)
    }
    override func setSelectedRanges(_ ranges:[NSValue],affinity:NSSelectionAffinity,stillSelecting:Bool) {
        super.setSelectedRanges(ranges,affinity:affinity,stillSelecting:stillSelecting)
        // AppKit defers textViewDidChangeSelection until the drag ends.
        if stillSelecting,selectedRange().length>0 {owner?.textSelected?()}
    }
    override func insertText(_ insertString:Any,replacementRange:NSRange) {
        // AppKit otherwise uses the editor-wide typing attributes for direct
        // insertText calls. Seed the transaction from the replaced/adjacent
        // source character so ordinary typing preserves the already-prepared
        // block typography; Comrak will correct it if the edit changes syntax.
        if replacementRange.location != NSNotFound,let storage=textStorage,storage.length>0 {
            let offset=min(replacementRange.location,storage.length-1)
            let inherited=storage.attributes(at:offset,effectiveRange:nil)
            typingAttributes=inherited.filter{$0.key == .font || $0.key == .foregroundColor}
        }
        if let text=insertString as? String,owner?.document.newline=="\r\n" {
            super.insertText(text.replacingOccurrences(of:"\r\n",with:"\n").replacingOccurrences(of:"\n",with:"\r\n"),replacementRange:replacementRange)
        } else {super.insertText(insertString,replacementRange:replacementRange)}
    }
    override func paste(_ sender:Any?) {
        if let text=NSPasteboard.general.string(forType:.string) {insertText(text,replacementRange:selectedRange())}
    }
    override func moveForward(_ sender:Any?) {
        if owner?.moveAcrossHiddenSource(backwards:false) != true {super.moveForward(sender)}
    }
    override func moveBackward(_ sender:Any?) {
        if owner?.moveAcrossHiddenSource(backwards:true) != true {super.moveBackward(sender)}
    }
    override func moveRight(_ sender:Any?) {
        if owner?.moveAcrossHiddenSource(backwards:false) != true {super.moveRight(sender)}
    }
    override func moveLeft(_ sender:Any?) {
        if owner?.moveAcrossHiddenSource(backwards:true) != true {super.moveLeft(sender)}
    }
    override func scrollToEndOfDocument(_ sender:Any?) {if let owner {owner.reveal(owner.document.source.count)}}
    override func scrollToBeginningOfDocument(_ sender:Any?) {owner?.reveal(0)}
    override func moveToBeginningOfDocument(_ sender:Any?) {owner?.reveal(0)}
    override func moveToEndOfDocument(_ sender:Any?) {if let owner {owner.reveal(owner.document.source.count)}}
    override func keyDown(with event:NSEvent) {
        let previousRevision=owner?.document.revision
        let previousSelection=selectedRange()
        let previousOrigin=owner?.viewportOrigin
        owner?.prepareForUserInteraction()
        if event.modifierFlags.contains(.command),!event.modifierFlags.contains(.shift) {
            if event.keyCode==125,let owner {owner.reveal(owner.document.source.count);return}
            if event.keyCode==126 {owner?.reveal(0);return}
        }
        super.keyDown(with:event)
        if let owner,let previousRevision,let previousOrigin {
            owner.finishCursorMovement(fromRevision:previousRevision,
                selection:previousSelection,viewportOrigin:previousOrigin)
        }
    }
}

/// One retained Swift document tree. Navigation never reloads text or invents geometry.
final class SourceEditor:NSView,NSTextViewDelegate,NSTextStorageDelegate,ScrollSource {
    enum NavigationAlignment {
        case minimalReveal
        case passiveReveal
        case top
        case readingAnchor
    }

    private struct NavigationRequest {
        let offset:Int
        let alignment:NavigationAlignment
    }

    let scroll:NSScrollView=SourceScrollView()
    let canvas=FlippedView()
    let textView:SourceTextView = {
        let storage=NSTextStorage()
        let manager=SourceCommentLayoutManager()
        let container=NSTextContainer(size:NSSize(width:0,height:CGFloat.greatestFiniteMagnitude))
        storage.addLayoutManager(manager);manager.addTextContainer(container)
        return SourceTextView(frame:.zero,textContainer:container)
    }()
    unowned let document:MarkdownDocument
    private let prepared:PreparedDocument
    private var dirtyRange:NSRange?=NSRange(location:0,length:0)
    private var measuredWidth:CGFloat = -1
    var viewportChanged:((NSRange)->Void)?
    var scrollGestureChanged:((Bool)->Void)?
    var textSelected:(()->Void)?
    var geometryChanged:(()->Void)?
    var scrollOverflow:((NSEvent)->Bool)?
    var navigationRequested:((Int)->Void)?
    var sourceClicked:(()->Void)?
    var commentHoverChanged:((Int?)->Void)?
    var sourceNavigationIntent:(()->Void)?
    private(set) var isScrolling=false
    private(set) var geometryRevision=0
    private var lastViewportGeometry:Int?
    private var lastViewportSize:NSSize = .zero
    private var changingLayout=false,localEdit=false
    private var proposedNativeEdit:(range:NSRange,replacement:String)?
    private var pendingEditViewport:(offset:Int,displacement:CGFloat,origin:CGFloat)?
    private var latestEditAnchor=0
    private var nativeLayoutRevision:Int?
    private var layoutCompletionScheduled=false
    private var layoutCompletionPaused=false
    private var pendingNavigation:NavigationRequest?
    private var retainedNavigationPin:NavigationRequest?
    private var observations=[NSObjectProtocol]()
    var resizeSession:ViewportResizeSession?
    private var highlightedRanges=[NSRange]()
    private var commentRanges=[NSRange]()
    private var paintedCommentRanges=[NSRange]()
    private var selectedCommentRange:NSRange?
    private var hoveredCommentRange:NSRange?
    private var emphasizedCommentPaintRanges=[NSRange]()
    private var commentRecordRanges=[NSRange]()
    // Newly inserted records own exactly the bytes added by that transaction,
    // including padding. Retain this provenance across parsing and UI edits.
    private var insertedCommentSourceRanges=[NSRange:NSRange]()
    private let commentPresentation=CommentSourcePresentation()
    var showsCommentSource=CommentSourcePreferences.isShown {
        didSet {
            guard showsCommentSource != oldValue else{return}
            // Folding metadata changes source geometry, not the semantic
            // viewport. Publish landmarks without selecting another bounded
            // preview window or rebuilding its unchanged DOM.
            refreshCommentSourcePresentation(notifyViewport:false)
            moveSelectionOutOfHiddenSource()
        }
    }
    var hiddenCommentSourceRanges:[NSRange] {commentPresentation.hiddenRanges}
    private var highlightRevision = -1
    private var deferredHighlights=[(Int,[SyntaxSpan],NSRange)]()
    private var loadedRevision = -1
    private var initialStylesReady:Bool
    private struct MeasuredLine {
        let range:NSRange,rect:NSRect
    }
    #if DEBUG
    private var debugCommentHighlightMutations=[NSRange]()
    var debugHasCompleteLayout:Bool {prepared.sourceLayout.firstEstimatedRange() == nil}
    var debugHasPendingNavigation:Bool {pendingNavigation != nil}
    func debugSetLayoutCompletionPaused(_ paused:Bool) {
        layoutCompletionPaused=paused
        if !paused {scheduleLayoutCompletion()}
    }
    var debugCommentRangeCount:Int {commentRanges.count}
    var debugHasSelectedCommentRange:Bool {selectedCommentRange != nil || hoveredCommentRange != nil}
    var debugHasHoveredCommentRange:Bool {hoveredCommentRange != nil}
    var debugSelectedCommentHasBorder:Bool {
        guard let semantic=hoveredCommentRange ?? selectedCommentRange,
              let range=commentPaintRanges(semantic).first,range.length>0 else{return false}
        return textView.layoutManager?.temporaryAttribute(.markatoCommentBorderColor,
            atCharacterIndex:range.location,effectiveRange:nil) != nil
    }
    func debugHoverComment(at offset:Int?) {commentHoverChanged?(offset)}
    func debugHasCommentBackground(at location:Int)->Bool {
        guard location>=0,location<textView.string.utf16.count else{return false}
        return textView.layoutManager?.temporaryAttribute(.backgroundColor,
            atCharacterIndex:location,effectiveRange:nil) != nil
    }
    func debugResetCommentHighlightMutations() {debugCommentHighlightMutations.removeAll()}
    var debugCommentHighlightMutationRanges:[NSRange] {debugCommentHighlightMutations}
    var debugCommentRecordCount:Int {commentRecordRanges.count}
    var debugLastEditRelayout:String?
    var debugCommentMinimumLineHeight:CGFloat? {
        guard let record=commentRecordRanges.first else{return nil}
        let manager=textView.layoutManager!
        manager.ensureLayout(forCharacterRange:record)
        let glyphs=manager.glyphRange(forCharacterRange:record,actualCharacterRange:nil)
        var heights=[CGFloat](),isFirst=true
        manager.enumerateLineFragments(forGlyphRange:glyphs) {_,used,_,_,_ in
            if isFirst {isFirst=false}else{heights.append(used.height)}
        }
        return heights.min() ?? manager.defaultLineHeight(for:textView.font ?? .systemFont(ofSize:13))
    }
    func debugBeginSourceClick() {sourceClicked?()}
    var debugResizeState:String {
        return "viewport=\(viewportOrigin), clipX=\(scroll.contentView.bounds.minX), textX=\(debugTextViewportX), resizeOrigin=\(String(describing:resizeSession?.sourceOrigin)), canvas=\(canvas.frame.height), visible=\(scroll.contentSize.height), measuredWidth=\(measuredWidth), frame=\(frame.size), scrollFrame=\(scroll.frame.size)"
    }
    var debugTextViewportX:CGFloat {
        textView.convert(NSPoint(x:textView.textContainerOrigin.x,y:0),to:scroll.contentView).x
    }
    var debugFirstLineViewportY:CGFloat {
        guard textView.string.count>0 else {
            let point=textView.convert(NSPoint(x:0,y:textView.textContainerOrigin.y),to:scroll.contentView)
            return point.y
        }
        let glyph=textView.layoutManager!.glyphIndexForCharacter(at:0)
        let line=textView.layoutManager!.lineFragmentUsedRect(forGlyphAt:glyph,effectiveRange:nil)
        return textView.convert(NSPoint(x:0,y:textView.textContainerOrigin.y+line.minY),to:scroll.contentView).y
    }
    #endif
    var contentRevision:Int {document.revision}
    var hasMeasuredLayout:Bool {(initialStylesReady || document.source.count==0) && nativeLayoutRevision==nil && !localEdit && !changingLayout && loadedRevision==document.revision}
    var viewportOrigin:CGFloat {scroll.contentView.bounds.minY}
    var contentHeight:CGFloat {canvas.bounds.height}
    var sourceLength:Int {document.source.count}
    var verticalLineScroll:CGFloat {scroll.verticalLineScroll}
    var isResizePositionPinned:Bool {resizeSession?.protectsViewport == true}
    var isLiveResizeDragging:Bool {resizeSession?.isDragging == true}
    var selection:NSRange {textView.selectedRange()}
    var documentRange:NSRange {NSRange(location:0,length:document.source.count)}
    var viewportAnchor:Int {renderedViewportAnchor}
    var editAnchor:Int {latestEditAnchor}
    var editAnchorViewportY:CGFloat {
        (renderedVerticalPosition(for:latestEditAnchor) ??
            (viewportOrigin+alignmentOffset))-viewportOrigin
    }
    var readingAnchorViewportY:CGFloat {alignmentOffset}
    var alignmentAnchor:Int {
        // The shared reading position may coincide exactly with the top of a
        // visual line. Sample just inside that line so TextKit cannot resolve
        // the boundary to the preceding line and therefore the prior heading.
        renderedOffset(atCanvasY:scroll.contentView.bounds.minY+alignmentOffset+2)
    }
    var visibleSourceRange:NSRange {
        if !initialStylesReady {return NSRange(location:0,length:0)}
        let top=scroll.contentView.bounds.minY,bottom=top+scroll.contentSize.height
        let rope=document.source
        let start=renderedOffset(atCanvasY:top+2)
        let end=max(start,renderedOffset(atCanvasY:bottom-2))
        // Parsing/highlight coverage uses complete logical lines even though
        // the visual hit test can return a wrapped-line continuation. Logical
        // boundaries are also valid retained-layout replacement boundaries.
        let first=rope.line(at:start),last=min(rope.lineCount,rope.line(at:end)+1)
        return rope.lines(first,last)
    }
    var fontSize:CGFloat=13 {
        didSet {
            guard fontSize != oldValue else{return}
            endScrollGesture()
            dirtyRange=NSRange(location:0,length:prepared.sourceLayout.length)
            relayoutPreservingViewport {
                let storage=self.textView.textStorage!
                storage.beginEditing()
                storage.enumerateAttribute(.font,in:self.documentRange) {value,range,_ in
                    guard let font=value as? NSFont else{return}
                    storage.addAttribute(.font,value:NSFontManager.shared.convert(font,toSize:font.pointSize*self.fontSize/oldValue),range:range)
                }
                storage.endEditing()
            }
        }
    }
    init(document:MarkdownDocument,prepared:PreparedDocument = PreparedDocument(),deferInitialLayout:Bool=false) {
        self.document=document;self.prepared=prepared;initialStylesReady = !deferInitialLayout;super.init(frame:.zero)
        scroll.contentView=SourceClipView()
        scroll.hasVerticalScroller=true;scroll.hasHorizontalScroller=false
        // Reserve the scroller width until the deferred first layout knows the
        // document height. Otherwise its late appearance narrows and rewraps
        // the source after reveal(0), allowing AppKit to move the clip origin.
        scroll.autohidesScrollers = !deferInitialLayout
        let verticalScroller=SourceScroller()
        verticalScroller.userWillScroll={ [weak self] in self?.prepareForUserScroll() }
        scroll.verticalScroller=verticalScroller
        scroll.backgroundColor = .textBackgroundColor;scroll.documentView=canvas
        addSubview(scroll);canvas.addSubview(textView)
        textView.owner=self;textView.delegate=self;textView.textStorage!.delegate=self
        textView.isRichText=false;textView.allowsUndo=false
        textView.isAutomaticQuoteSubstitutionEnabled=false;textView.isAutomaticDashSubstitutionEnabled=false
        textView.isAutomaticTextReplacementEnabled=false;textView.isAutomaticSpellingCorrectionEnabled=false
        textView.isContinuousSpellCheckingEnabled=false
        textView.textContainerInset=NSSize(width:16,height:16)
        textView.isVerticallyResizable=false;textView.isHorizontallyResizable=false
        textView.textContainer!.widthTracksTextView=true;textView.textContainer!.heightTracksTextView=false
        // TextKit lays out exact geometry only where it is needed. The retained
        // layout tree carries an estimate for untouched regions and replaces it
        // with measured lines without changing the scrolling interfaces.
        textView.layoutManager!.delegate=commentPresentation
        textView.layoutManager!.allowsNonContiguousLayout=true
        textView.layoutManager!.backgroundLayoutEnabled=false
        textView.autoresizingMask=[];textView.backgroundColor = .textBackgroundColor
        textView.setAccessibilityLabel("Markdown source")
        scroll.contentView.postsBoundsChangedNotifications=true
        scroll.contentView.postsFrameChangedNotifications=true
        let sourceScroll=scroll as! SourceScrollView
        sourceScroll.userWillScroll={ [weak self] in self?.prepareForUserScroll() }
        sourceScroll.consumeScroll={ [weak self] event in self?.scrollOverflow?(event) ?? false }
        let center=NotificationCenter.default
        observations.append(center.addObserver(forName:CommentSourcePreferences.didChange,object:nil,queue:.main) { [weak self] _ in
            MainActor.assumeIsolated {self?.showsCommentSource=CommentSourcePreferences.isShown}
        })
        observations.append(center.addObserver(forName:NSView.boundsDidChangeNotification,object:scroll.contentView,queue:.main) { [weak self] _ in self?.clipBoundsDidChange() })
        observations.append(center.addObserver(forName:NSView.frameDidChangeNotification,object:scroll.contentView,queue:.main) { [weak self] _ in self?.needsLayout=true })
        observations.append(center.addObserver(forName:NSScrollView.willStartLiveScrollNotification,object:scroll,queue:.main) { [weak self] _ in self?.beginScrollGesture() })
        observations.append(center.addObserver(forName:NSScrollView.didEndLiveScrollNotification,object:scroll,queue:.main) { [weak self] _ in self?.endScrollGesture() })
    }
    required init?(coder:NSCoder) {fatalError()}
    deinit {for observation in observations {NotificationCenter.default.removeObserver(observation)}}
    func captureResizeAnchor()->(offset:Int,displacement:CGFloat,origin:CGFloat) {
        let origin=scroll.contentView.bounds.minY
        let offset=renderedViewportAnchor
        let y=renderedVerticalPosition(for:offset) ?? origin
        traceResize("source.capture",anchorY:y)
        return (offset,origin-y,origin)
    }
    func beginResize(_ session:ViewportResizeSession) {
        resizeSession=session
        (scroll.contentView as? SourceClipView)?.resizeSession=session
        traceResize("source.begin")
    }
    func finishResizeLayout() {
        guard let session=resizeSession,session.protectsViewport else{return}
        layoutSubtreeIfNeeded()
        guard let y=renderedVerticalPosition(for:session.sourceOffset) else{return}
        traceResize("source.finish.before",anchorY:y)
        let origin=max(0,y+session.sourceDisplacement)
        session.sourceOrigin=origin
        canvas.frame.size.height=max(canvas.frame.height,origin+scroll.contentSize.height)
        let clip=scroll.contentView
        clip.scroll(to:NSPoint(x:clip.bounds.minX,y:origin))
        scroll.reflectScrolledClipView(clip)
        traceResize("source.finish.after",anchorY:y)
    }
    private func clearResizePin() {
        if resizeSession != nil {traceResize("source.clearPin")}
        resizeSession?.end()
        resizeSession=nil
        (scroll.contentView as? SourceClipView)?.resizeSession=nil
    }
    fileprivate func prepareForUserInteraction() {
        clearResizePin();pendingNavigation=nil;retainedNavigationPin=nil
    }
    private func prepareForUserScroll() {
        prepareForUserInteraction()
        // Explicit navigation supersedes a viewport restoration captured for
        // an edit whose native layout has not finished yet. Letting that stale
        // restoration run would pull the source back and make the synchronized
        // preview appear to stutter in the opposite direction.
        pendingEditViewport=nil
        // AppKit's live-scroll notifications are lifecycle hints, not a
        // reliable declaration of user intent: editing a reflowing comment
        // record can leave a synthetic live-scroll interval open. Publish
        // every explicit source interaction independently so it always takes
        // ownership of the synchronized preview.
        sourceNavigationIntent?()
    }
    func beginScrollGesture() {
        guard !isScrolling else{return}
        pendingNavigation=nil;retainedNavigationPin=nil
        isScrolling=true;scrollGestureChanged?(true)
    }
    func endScrollGesture() {
        guard isScrolling else{return}
        isScrolling=false;applyDeferredHighlights();scrollGestureChanged?(false)
    }
    override func setFrameSize(_ size:NSSize) {
        if size != frame.size {endScrollGesture()}
        super.setFrameSize(size);needsLayout=true
    }
    override func layout() {
        super.layout()
        // Updating the document's edited state can synchronously redraw its
        // window title inside a native character transaction. Defer geometry
        // until that transaction has closed, including pending pane resizing.
        guard nativeLayoutRevision==nil,!localEdit,!changingLayout else{return}
        let changed=scroll.frame.size != bounds.size || abs(canvas.frame.width-scroll.contentSize.width)>0.1
        guard changed || loadedRevision<0 else{return}
        traceResize("source.layout.begin")
        changingLayout=true
        let session=resizeSession?.protectsViewport == true ? resizeSession:nil
        if let session {canvas.frame.size.height=max(canvas.frame.height,session.sourceOrigin+bounds.height)}
        scroll.frame=bounds
        if loadedRevision<0 {reload(preserving:NSRange(location:0,length:0))}else{updateDimensions()}
        if let session,let y=renderedVerticalPosition(for:session.sourceOffset) {
            traceResize("source.layout.anchor",anchorY:y)
            session.sourceOrigin=max(0,y+session.sourceDisplacement)
            scroll.contentView.scroll(to:NSPoint(x:0,y:session.sourceOrigin))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        changingLayout=false;geometryChanged?();notifyViewport()
        traceResize("source.layout.end")
    }
    func traceResize(_ event:String,anchorY:CGFloat?=nil) {
        let clip=scroll.contentView.bounds
        let session=resizeSession
        ResizeTrace.record(event,"clip=\(clip.origin) clipSize=\(clip.size) pane=\(bounds.size) scroll=\(scroll.frame.size) canvas=\(canvas.frame.size) text=\(textView.frame) textInset=\(textView.textContainerOrigin) width=\(measuredWidth) anchorOffset=\(String(describing:session?.sourceOffset)) anchorY=\(String(describing:anchorY)) pinnedOrigin=\(String(describing:session?.sourceOrigin)) displacement=\(String(describing:session?.sourceDisplacement)) drag=\(String(describing:session?.isDragging)) protect=\(String(describing:session?.protectsViewport))")
    }
    private var baseAttributes:[NSAttributedString.Key:Any] {
        [.font:NSFont.monospacedSystemFont(ofSize:fontSize,weight:.regular),.foregroundColor:NSColor.textColor]
    }
    private func seedEstimatedLayout(width:CGFloat) {
        let rope=document.source
        guard rope.count>0 else {
            prepared.sourceLayout.replaceSuffix(at:0,with:[],origin:Double(textView.textContainerInset.height));return
        }
        let font=baseAttributes[.font] as! NSFont
        let lineHeight=ceil(textView.layoutManager!.defaultLineHeight(for:font))
        let characterWidth=max(1,("0" as NSString).size(withAttributes:[.font:font]).width)
        let columns=max(1,floor(width/characterWidth))
        // The larger of logical lines and packed character rows is a stable
        // whole-document estimate. Adding them would count every short line
        // twice and put TextKit's noncontiguous fragments far from the canvas.
        let visualLines=max(1,max(Double(rope.lineCount),Double(rope.count)/Double(columns)))
        prepared.sourceLayout.replaceSuffix(at:0,with:[LayoutIndex.Line(length:rope.count,advance:visualLines*lineHeight,height:lineHeight,estimated:true)],origin:Double(textView.textContainerInset.height))
    }
    /// Source syntax is deliberately paint-only. Changing font metrics here
    /// would invalidate wrapped-line geometry and turn coloring a viewport into
    /// a TextKit layout operation. The preview retains semantic typography.
    private func syntaxColor(_ kind:MarkdownKind)->NSColor? {
        if kind.isHeading {return .systemIndigo}
        if kind == .strongEmphasis || kind == .emphasis || kind == .strikethrough {return .systemOrange}
        if kind.isMark {return .secondaryLabelColor}
        if kind == .link || kind == .url {return .linkColor}
        if kind == .mathBlock || kind == .mathInline {return .systemPurple}
        return nil
    }
    private func updateDimensions() {
        defer {scheduleLayoutCompletion()}
        #if DEBUG
        let work=TimingDiagnostics.shared.begin("source.layout")
        var timingValues=["documentCharacters":Double(document.source.count),"width":Double(scroll.contentSize.width)]
        defer {TimingDiagnostics.shared.end(work,values:timingValues)}
        #endif
        let width=max(1,scroll.contentSize.width-32)
        let widthChanged=abs(width-measuredWidth)>0.001
        if widthChanged {
            if prepared.sourceLayout.hasEstimates(in:NSRange(location:0,length:prepared.sourceLayout.length)) {
                seedEstimatedLayout(width:width)
                let rope=document.source
                dirtyRange=rope.lines(0,min(rope.lineCount,80))
            } else {dirtyRange=NSRange(location:0,length:prepared.sourceLayout.length)}
            measuredWidth=width
        }
        guard let dirtyRange else {
            setCanvasSize(width:scroll.contentSize.width,
                naturalHeight:max(scroll.contentSize.height,textView.frame.maxY+32))
            return
        }
        guard initialStylesReady || document.source.count==0 else {
            textView.frame.size.width=max(1,scroll.contentSize.width)
            setCanvasSize(width:scroll.contentSize.width,naturalHeight:scroll.contentSize.height)
            return
        }
        geometryRevision += 1
        textView.typingAttributes=baseAttributes
        textView.frame.size.width=max(1,scroll.contentSize.width)
        textView.textContainer!.containerSize=NSSize(width:width,height:.greatestFiniteMagnitude)
        let manager=textView.layoutManager!,container=textView.textContainer!
        // Measure only affected paragraphs. The tree retains both sides, and
        // changes to source length/height shift its suffix through subtree sums.
        let replacingCompleteIndex=dirtyRange.location==0 && dirtyRange.length==prepared.sourceLayout.length
            && !prepared.sourceLayout.hasEstimates(in:dirtyRange)
        let boundary=dirtyRange.location
        let end=min(document.source.count,NSMaxRange(dirtyRange)+document.source.count-prepared.sourceLayout.length)
        let characters=NSRange(location:boundary,length:max(0,end-boundary))
        if replacingCompleteIndex {manager.ensureLayout(for:container)}
        else {manager.ensureLayout(forCharacterRange:characters)}
        let glyphs=manager.glyphRange(forCharacterRange:characters,actualCharacterRange:nil)
        var measured=[MeasuredLine]()
        manager.enumerateLineFragments(forGlyphRange:glyphs) {_,used,_,glyphs,_ in
            let characters=manager.characterRange(forGlyphRange:glyphs,actualGlyphRange:nil)
            if characters.length>0 {
                measured.append(MeasuredLine(range:characters,rect:used.offsetBy(dx:self.textView.textContainerInset.width,dy:self.textView.textContainerInset.height)))
            }
        }
        let followingY:CGFloat?
        let measuredEnd=measured.last.map{NSMaxRange($0.range)} ?? NSMaxRange(characters)
        if measuredEnd<document.source.count {
            let followingGlyph=manager.glyphIndexForCharacter(at:measuredEnd)
            followingY=manager.lineFragmentUsedRect(forGlyphAt:followingGlyph,effectiveRange:nil).minY+textView.textContainerInset.height
        } else {followingY=nil}
        let lines=measured.enumerated().map {index,line in
            let next=index+1<measured.count ? measured[index+1].rect.minY:followingY ?? line.rect.maxY
            // AppKit can report overlapping character ranges for neighboring
            // fragments after a CRLF/Unicode edit or folding. Partition by
            // successive line starts so each UTF-16 unit is indexed once.
            let length:Int
            let end=index+1<measured.count ? measured[index+1].range.location:
                replacingCompleteIndex ? document.source.count:NSMaxRange(line.range)
            length=end-line.range.location
            return LayoutIndex.Line(length:length,advance:Double(next-line.rect.minY),height:Double(line.rect.height))
        }
        // Hidden comment glyphs can join the requested paragraph to a later
        // visible line. Replace the actual measured character span, including
        // that folded tail, rather than duplicating it in the retained index.
        let replacementRange:NSRange
        if let first=measured.first,let last=measured.last,!replacingCompleteIndex {
            let delta=document.source.count-prepared.sourceLayout.length
            replacementRange=NSRange(location:first.range.location,
                length:max(0,NSMaxRange(last.range)-first.range.location-delta))
        } else {replacementRange=dirtyRange}
        prepared.sourceLayout.replace(replacementRange,with:lines,origin:measured.first.map{Double($0.rect.minY)})
        if NSMaxRange(characters)==document.source.count,let last=measured.last {
            prepared.sourceLayout.fitEstimatedHeight(to:Double(last.rect.maxY))
        }
        self.dirtyRange=nil
        #if DEBUG
        timingValues["measuredLines"]=Double(lines.count)
        timingValues["retainedCharacters"]=Double(prepared.sourceLayout.length-lines.reduce(0){$0+$1.length})
        #endif
        let frameHeight:CGFloat
        if replacingCompleteIndex {
            let height=max(manager.usedRect(for:container).maxY,manager.extraLineFragmentRect.maxY)
            frameHeight=height+textView.textContainerInset.height*2+32
        } else {
            frameHeight=max(scroll.contentSize.height,CGFloat(prepared.sourceLayout.height)+textView.textContainerInset.height+32)
        }
        textView.frame=NSRect(x:0,y:0,width:scroll.contentSize.width,height:frameHeight)
        setCanvasSize(width:scroll.contentSize.width,
            naturalHeight:max(scroll.contentSize.height,textView.frame.maxY+32))
    }
    private func setCanvasSize(width:CGFloat,naturalHeight:CGFloat) {
        let pinnedBottom=resizeSession.flatMap{$0.protectsViewport ? $0.sourceOrigin+scroll.contentSize.height:nil} ?? 0
        canvas.frame.size=NSSize(width:width,height:max(naturalHeight,pinnedBottom))
    }
    func reload(preserving selection:NSRange) {
        guard !textView.hasMarkedText() else{return}
        let previousChanging=changingLayout;changingLayout=true
        if loadedRevision != document.revision {
            dirtyRange=NSRange(location:0,length:prepared.sourceLayout.length)
            #if DEBUG
            let materializeWork=TimingDiagnostics.shared.begin("source.text.materialize")
            #endif
            let text=document.takeInitialText(for:document.revision) ?? document.source.string
            #if DEBUG
            TimingDiagnostics.shared.end(materializeWork)
            let assignWork=TimingDiagnostics.shared.begin("source.text.assign")
            #endif
            textView.string=text
            #if DEBUG
            TimingDiagnostics.shared.end(assignWork)
            let attributesWork=TimingDiagnostics.shared.begin("source.text.attributes")
            #endif
            textView.textStorage!.setAttributes(baseAttributes,range:documentRange)
            #if DEBUG
            TimingDiagnostics.shared.end(attributesWork)
            #endif
            highlightedRanges.removeAll();deferredHighlights.removeAll();highlightRevision=document.revision
        }
        loadedRevision=document.revision
        precondition(selection.location>=0 && NSMaxRange(selection)<=document.source.count)
        textView.setSelectedRange(selection)
        updateDimensions();changingLayout=previousChanging
    }
    private func invalidateLayout(in range:NSRange) {
        let rope=document.source,index=prepared.sourceLayout
        let start=rope.lineStart(max(0,rope.line(at:range.location)-1))
        let lastLine=rope.line(at:min(rope.count,NSMaxRange(range)))+2
        let end=lastLine>=rope.lineCount ? rope.count:rope.lineStart(lastLine)
        // Pending character transactions use current source coordinates; the
        // retained layout still uses the previous revision's coordinates.
        let delta=rope.count-index.length
        func oldPosition(_ offset:Int,end:Bool)->Int {
            guard let dirty=dirtyRange,delta != 0 else{return min(offset,index.length)}
            if offset<=dirty.location {return offset}
            if offset>=NSMaxRange(dirty)+delta {return offset-delta}
            return end ? NSMaxRange(dirty):dirty.location
        }
        let a=max(0,min(index.length,oldPosition(start,end:false)))
        let b=max(a,min(index.length,oldPosition(end,end:true)))
        let first=index.position(at:a)?.range.location ?? a
        let last=b<index.length ? index.position(at:b).map{NSMaxRange($0.range)} ?? b:b
        let affected=NSRange(location:first,length:last-first)
        dirtyRange=dirtyRange.map{NSUnionRange($0,affected)} ?? affected
    }
    private func offset(atCanvasY y:CGFloat,endOfLine:Bool=false)->Int {
        guard let line=prepared.sourceLayout.position(atY:Double(y)) else{return document.source.count}
        return endOfLine ? NSMaxRange(line.range):line.range.location
    }
    private func rect(for offset:Int)->NSRect? {
        guard let line=prepared.sourceLayout.position(at:offset) else{return nil}
        return NSRect(x:textView.textContainerInset.width,y:line.y,width:1,height:line.height)
    }
    private func renderedOffset(atCanvasY canvasY:CGFloat)->Int {
        guard document.source.count>0 else{return 0}
        guard let manager=textView.layoutManager,let container=textView.textContainer else{return 0}
        guard (textView.textStorage?.length ?? 0)>0 else{return 0}
        // Work in the text-container coordinate system. NSTextView's insertion
        // hit test can resolve an inset point against a nearby laid fragment,
        // which is not necessarily the line painted at the clip edge when
        // noncontiguous layout is enabled. TextKit's glyph hit test identifies
        // that visual line directly, including a wrapped continuation line.
        let local=textView.convert(NSPoint(x:0,y:canvasY),from:canvas)
        let point=NSPoint(x:1,y:max(0,local.y-textView.textContainerOrigin.y))
        let glyph=manager.glyphIndex(for:point,in:container)
        var lineGlyphs=NSRange()
        manager.lineFragmentUsedRect(forGlyphAt:glyph,effectiveRange:&lineGlyphs)
        return min(document.source.count,manager.characterIndexForGlyph(at:lineGlyphs.location))
    }
    private var renderedViewportAnchor:Int {renderedOffset(atCanvasY:scroll.contentView.bounds.minY+3)}
    private func renderedVerticalPosition(for offset:Int)->CGFloat? {
        let nativeLength=textView.textStorage?.length ?? 0
        if offset==document.source.count,nativeLength==document.source.count {return canvas.bounds.height}
        guard nativeLength>0 else{return nil}
        let character=min(max(0,offset),nativeLength-1)
        guard let manager=textView.layoutManager else{return nil}
        manager.ensureLayout(forCharacterRange:NSRange(location:character,length:1))
        let glyph=manager.glyphIndexForCharacter(at:character)
        guard glyph<manager.numberOfGlyphs else {
            let local=NSPoint(x:textView.textContainerOrigin.x,
                y:textView.textContainerOrigin.y+manager.extraLineFragmentRect.minY)
            return textView.convert(local,to:canvas).y
        }
        let line=manager.lineFragmentUsedRect(forGlyphAt:glyph,effectiveRange:nil)
        let local=NSPoint(x:textView.textContainerOrigin.x,y:textView.textContainerOrigin.y+line.minY)
        return textView.convert(local,to:canvas).y
    }
    /// TextKit visual lines may span the edge of a logical-line request. A
    /// retained measured line is indivisible, so every incremental replacement
    /// expands through any measured visual line touched by either edge.
    private func layoutReplacementRange(expanding range:NSRange)->NSRange {
        let index=prepared.sourceLayout
        let start=min(index.length,max(0,range.location))
        let end=min(index.length,max(start,NSMaxRange(range)))
        let boundary=start<index.length ? index.position(at:start)?.range.location ?? start:start
        let boundaryEnd=end<index.length
            ? index.position(at:end).map{NSMaxRange($0.range)} ?? end
            : index.length
        return NSRange(location:boundary,length:max(0,boundaryEnd-boundary))
    }
    private func refineLayout(around requested:NSRange) {
        let rope=document.source,index=prepared.sourceLayout
        guard requested.length>0,index.hasEstimates(in:requested),nativeLayoutRevision==nil,!localEdit else{return}
        let first=max(0,rope.line(at:requested.location)-12)
        let last=min(rope.lineCount,rope.line(at:NSMaxRange(requested))+80)
        let range=rope.lines(first,last)
        guard range.length>0,index.hasEstimates(in:range) else{return}
        // Exact viewport coverage is expressed in source/logical-line bounds.
        // Expand it to the retained tree's current visual-line boundaries
        // before replacement; a wrapped measured line cannot be split.
        let affected=layoutReplacementRange(expanding:range)
        let currentAnchor=renderedViewportAnchor
        let session=resizeSession?.protectsViewport == true ? resizeSession:nil
        let anchor=session?.sourceOffset ?? currentAnchor
        let displacement=session?.sourceDisplacement ??
            scroll.contentView.bounds.minY-(renderedVerticalPosition(for:currentAnchor) ?? scroll.contentView.bounds.minY)
        changingLayout=true;dirtyRange=affected;updateDimensions()
        let restoredY=renderedVerticalPosition(for:anchor)
        if let y=restoredY {
            let origin=max(0,y+displacement)
            session?.sourceOrigin=origin
            scroll.contentView.scroll(to:NSPoint(x:0,y:origin))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        changingLayout=false;geometryChanged?()
    }
    private func scheduleLayoutCompletion() {
        guard !layoutCompletionPaused,initialStylesReady,document.source.count>0,
              !layoutCompletionScheduled else{return}
        guard prepared.sourceLayout.firstEstimatedRange() != nil else {
            guard pendingNavigation != nil || retainedNavigationPin != nil else{return}
            layoutCompletionScheduled=true
            DispatchQueue.main.async { [weak self] in
                self?.layoutCompletionScheduled=false
                self?.fulfillPendingNavigationIfReady()
            }
            return
        }
        layoutCompletionScheduled=true
        DispatchQueue.main.async { [weak self] in self?.completeLayoutBatch() }
    }
    private func completeLayoutBatch() {
        layoutCompletionScheduled=false
        guard !layoutCompletionPaused else{return}
        guard initialStylesReady,loadedRevision==document.revision else{return}
        guard nativeLayoutRevision==nil,!localEdit,!changingLayout,dirtyRange==nil else {
            scheduleLayoutCompletion();return
        }
        guard let estimated=prepared.sourceLayout.firstEstimatedRange() else {
            fulfillPendingNavigationIfReady();return
        }
        let rope=document.source
        let first=rope.line(at:estimated.location)
        let batch=layoutReplacementRange(
            expanding:rope.lines(first,min(rope.lineCount,first+128)))
        guard batch.length>0 else{return}
        dirtyRange=batch
        relayoutPreservingViewport {}
        fulfillPendingNavigationIfReady()
        scheduleLayoutCompletion()
    }
    private func fulfillPendingNavigationIfReady() {
        guard let request=pendingNavigation ?? retainedNavigationPin else{return}
        let prefixEnd=request.offset==document.source.count
            ? document.source.count:min(document.source.count,request.offset+1)
        guard prefixEnd==0 || !prepared.sourceLayout.hasEstimates(in:NSRange(location:0,length:prefixEnd)) else{return}
        pendingNavigation=nil
        retainedNavigationPin=nil
        performNavigation(request)
    }
    func verticalPosition(for offset:Int)->CGFloat? {
        // EOF has no glyph. Its coordinate is the explicit document boundary.
        if offset==document.source.count {return canvas.bounds.height}
        return rect(for:offset)?.minY
    }
    func alignmentVerticalPosition(for offset:Int)->CGFloat? {renderedVerticalPosition(for:offset)}
    #if DEBUG
    func debugMeasuredPosition(for offset:Int)->CGFloat {
        guard let y=verticalPosition(for:offset) else{preconditionFailure("Missing native position at \(offset)")}
        return y
    }
    func debugAlignViewport(at offset:Int,viewportY:CGFloat) {
        clearResizePin()
        prepareForUserScroll()
        beginScrollGesture()
        let position=min(max(0,offset),document.source.count)
        refineLayout(around:NSRange(location:position,length:max(1,min(1024,document.source.count-position))))
        guard let y=renderedVerticalPosition(for:position) else{preconditionFailure("Missing native resize anchor")}
        changingLayout=true
        scroll.contentView.scroll(to:NSPoint(x:0,y:max(0,y-viewportY)))
        scroll.reflectScrolledClipView(scroll.contentView)
        changingLayout=false;notifyViewport();endScrollGesture()
    }
    func debugScrollViewport(by delta:CGFloat) {
        clearResizePin()
        changingLayout=true
        let end=max(0,canvas.bounds.height-scroll.contentSize.height)
        let origin=min(end,max(0,scroll.contentView.bounds.minY+delta))
        scroll.contentView.scroll(to:NSPoint(x:0,y:origin))
        scroll.reflectScrolledClipView(scroll.contentView)
        changingLayout=false;notifyViewport(scrolling:true)
    }
    func debugPrepareForUserScroll() {prepareForUserScroll()}
    /// Models an AppKit clip correction caused by active-caret/layout
    /// settlement. This changes the observed source origin without expressing
    /// new user navigation intent.
    func debugApplyPassiveViewportCorrection(by delta:CGFloat) {
        changingLayout=true
        let end=max(0,canvas.bounds.height-scroll.contentSize.height)
        let origin=min(end,max(0,scroll.contentView.bounds.minY+delta))
        scroll.contentView.scroll(to:NSPoint(x:0,y:origin))
        scroll.reflectScrolledClipView(scroll.contentView)
        changingLayout=false;notifyViewport()
    }
    func debugClickInsertionPoint(at offset:Int) {
        let position=min(max(0,offset),document.source.count)
        prepareForUserInteraction()
        textView.setSelectedRange(NSRange(location:position,length:0))
        textView.scrollRangeToVisible(NSRange(location:position,length:0))
    }
    func debugRenderedOffset(atViewportY y:CGFloat)->Int {
        renderedOffset(atCanvasY:scroll.contentView.bounds.minY+y)
    }
    var debugPinnedViewportIsRepresentable:Bool {
        guard let session=resizeSession,session.protectsViewport else{return true}
        let origin=session.sourceOrigin
        return canvas.bounds.height+0.01>=origin+scroll.contentSize.height
    }
    func debugApplyNaturalCanvasHeight(_ height:CGFloat) {
        setCanvasSize(width:scroll.contentSize.width,naturalHeight:height)
        scroll.reflectScrolledClipView(scroll.contentView)
    }
    func debugViewportY(for offset:Int)->CGFloat? {
        verticalPosition(for:offset).map{$0-scroll.contentView.bounds.minY}
    }
    func debugRenderedViewportY(for offset:Int)->CGFloat? {
        renderedVerticalPosition(for:offset).map{$0-scroll.contentView.bounds.minY}
    }
    var debugRenderedViewportAnchor:Int {renderedViewportAnchor}
    func debugRelayoutVisibleViewport() {
        dirtyRange=visibleSourceRange
        relayoutPreservingViewport {}
    }
    func debugLineHeight(for offset:Int)->CGFloat? {rect(for:offset)?.height}
    #endif
    var alignmentOffset:CGFloat {
        CGFloat(ScrollLandmarks.alignmentOffset(at:Double(scroll.contentView.bounds.minY),sourceHeight:Double(canvas.bounds.height),viewportHeight:Double(scroll.contentSize.height)))
    }
    private func transformedViewportOffset(_ offset:Int,through edit:SourceEdit)->Int {
        let end=NSMaxRange(edit.range),delta=edit.insertedLength-edit.range.length
        if edit.range.length==0 {
            return edit.range.location<offset ? offset+edit.insertedLength:offset
        }
        if end<=offset {return offset+delta}
        if edit.range.location>=offset {return offset}
        return edit.range.location+min(edit.insertedLength,max(0,offset-edit.range.location))
    }
    private func relayoutPreservingViewport(through edit:SourceEdit?=nil,
                                            preferredAnchor:Int?=nil,notifyViewport shouldNotifyViewport:Bool=true,
                                            _ change:()->Void) {
        let anchor=preferredAnchor ?? renderedViewportAnchor,oldOrigin=scroll.contentView.bounds.minY
        let oldPosition=renderedVerticalPosition(for:anchor)
        let restoredAnchor=edit.map{transformedViewportOffset(anchor,through:$0)} ?? anchor
        changingLayout=true;change();updateDimensions()
        if let session=resizeSession,session.protectsViewport,
           let y=renderedVerticalPosition(for:session.sourceOffset) {
            let origin=max(0,y+session.sourceDisplacement)
            session.sourceOrigin=origin
            scroll.contentView.scroll(to:NSPoint(x:0,y:origin))
        } else if oldOrigin<=0.001 {scroll.contentView.scroll(to:.zero)}
        else if let before=oldPosition,let after=renderedVerticalPosition(for:restoredAnchor) {
            let restoredOrigin=max(0,after+oldOrigin-before)
            scroll.contentView.scroll(to:NSPoint(x:0,y:restoredOrigin))
            #if DEBUG
            if edit != nil {
                debugLastEditRelayout="anchor=\(anchor)->\(restoredAnchor), y=\(before)->\(after), origin=\(oldOrigin)->\(restoredOrigin)"
            }
            #endif
        }
        scroll.reflectScrolledClipView(scroll.contentView)
        changingLayout=false;geometryChanged?()
        if shouldNotifyViewport {notifyViewport()}
    }
    func documentEdited(selection:NSRange,edit:SourceEdit,semanticAnchor:Int?=nil) {
        // Any document edit starts a new center-synchronized positioning
        // event. Resize pinning lasts through resize completion and queued
        // resize layout only; it must not survive into an edit.
        clearResizePin()
        pendingNavigation=nil;retainedNavigationPin=nil
        let insertedText=edit.insertedLength>0
            ? document.source.string(in:NSRange(location:edit.range.location,length:edit.insertedLength)):""
        let insertedAnchor:Int = {
            guard edit.insertedLength>0 else{return edit.range.location}
            let inserted=insertedText as NSString
            var cursor=inserted.length
            while cursor>0,
                  let scalar=UnicodeScalar(inserted.character(at:cursor-1)),
                  CharacterSet.whitespacesAndNewlines.contains(scalar) {cursor -= 1}
            return edit.range.location+max(0,cursor-1)
        }()
        latestEditAnchor=min(document.source.count,max(0,semanticAnchor ?? insertedAnchor))
        highlightRevision=document.revision;deferredHighlights.removeAll()
        let delta=edit.insertedLength-edit.range.length,end=NSMaxRange(edit.range)
        // NSTextStorage carries temporary attributes through its edit. Keep
        // our range bookkeeping in the same coordinates so the subsequent
        // model reconciliation can diff highlights instead of repainting every
        // comment in the document.
        commentRanges=commentRanges.map {MarkdownComments.transformedAnchorRange($0,through:edit)}
        selectedCommentRange=selectedCommentRange.map {
            MarkdownComments.transformedAnchorRange($0,through:edit)
        }
        hoveredCommentRange=hoveredCommentRange.map {
            MarkdownComments.transformedAnchorRange($0,through:edit)
        }
        paintedCommentRanges=paintedCommentRanges.map {
            MarkdownComments.transformedAnchorRange($0,through:edit)
        }
        // A replacement can add or remove many wrapped rows. Pin a visible
        // source point outside the replaced range, preferring following text,
        // so every model-driven edit preserves the surrounding source view.
        // This is the general form of the stability rule formerly applied
        // only to serialized comment records.
        #if DEBUG
        let viewportAnchorWork=TimingDiagnostics.shared.begin("source.edit.anchor")
        #endif
        let editViewportAnchor:Int? = {
            let top=scroll.contentView.bounds.minY,bottom=top+scroll.contentSize.height
            let oldText=textView.string as NSString
            var following=min(oldText.length,NSMaxRange(edit.range)+(edit.range.length==0 ? 1:0))
            while following<oldText.length,
                  let scalar=UnicodeScalar(oldText.character(at:following)),
                  CharacterSet.whitespacesAndNewlines.contains(scalar) {following += 1}
            return [following,edit.range.location].first {offset in
                guard let y=renderedVerticalPosition(for:offset) else{return false}
                return y>=top-2 && y<=bottom+2
            }
        }()
        #if DEBUG
        TimingDiagnostics.shared.end(viewportAnchorWork,values:["revision":Double(document.revision)])
        #endif
        func shiftedRecordRange(_ record:NSRange)->NSRange {
            if NSMaxRange(record)<=edit.range.location {return record}
            let start:Int
            if record.location>=end {start=record.location+delta}
            else {start=min(record.location,edit.range.location)}
            let oldEnd=NSMaxRange(record)
            let newEnd=oldEnd>=end ? oldEnd+delta:max(start,edit.range.location+edit.insertedLength)
            return NSRange(location:max(0,start),length:max(0,newEnd-start))
        }
        insertedCommentSourceRanges=Dictionary(uniqueKeysWithValues:insertedCommentSourceRanges.compactMap {record,fold in
            guard !(edit.range != record && edit.range.location<=record.location && NSMaxRange(edit.range)>=NSMaxRange(record)) else{return nil}
            // Editing padding explicitly in source relinquishes its ownership.
            let touchesFold=NSIntersectionRange(edit.range,fold).length>0 ||
                (edit.range.length==0 && edit.range.location>fold.location && edit.range.location<NSMaxRange(fold))
            let withinRecord=edit.range.location>=record.location && NSMaxRange(edit.range)<=NSMaxRange(record)
            guard !touchesFold || withinRecord else{return nil}
            return (shiftedRecordRange(record),shiftedRecordRange(fold))
        })
        commentRecordRanges=commentRecordRanges.compactMap {record in
            // Deleting a passage also removes the records wholly inside it.
            // An exact record replacement comes from the comment editor.
            if edit.range != record,edit.range.location<=record.location,NSMaxRange(edit.range)>=NSMaxRange(record) {return nil}
            let next=shiftedRecordRange(record)
            return next.length>0 ? next:nil
        }
        commentPresentation.hiddenRanges=commentPresentation.hiddenRanges.map(shiftedRecordRange).filter{$0.length>0}
        // Discover records in the edit before TextKit sees the replacement.
        // Waiting for the background document parse paints the raw record for
        // one frame and then folds it, visibly moving the surrounding text.
        if insertedText.contains(MarkdownComments.marker) {
            let incoming=MarkdownComments.records(in:insertedText)
            for value in incoming {
                let relative=value.recordRange
                let record=NSRange(location:edit.range.location+relative.location,length:relative.length)
                guard !commentRecordRanges.contains(record) else{continue}
                commentRecordRanges.append(record)
                if edit.range.length==0,incoming.count==1,
                   MarkdownComments.standaloneSourceRange(record,in:document.source) != nil {
                    let text=insertedText as NSString
                    let before=text.substring(to:relative.location)
                    let after=text.substring(from:NSMaxRange(relative))
                    if before.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                       after.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                        insertedCommentSourceRanges[record]=NSRange(location:edit.range.location,length:edit.insertedLength)
                    }
                }
            }
            commentRecordRanges.sort{$0.location<$1.location}
        }
        highlightedRanges=highlightedRanges.flatMap {range -> [NSRange] in
            if NSMaxRange(range)<=edit.range.location {return [range]}
            if range.location>=end {return [NSRange(location:range.location+delta,length:range.length)]}
            var retained=[NSRange]()
            if range.location<edit.range.location {retained.append(NSRange(location:range.location,length:edit.range.location-range.location))}
            if NSMaxRange(range)>end {retained.append(NSRange(location:end+delta,length:NSMaxRange(range)-end))}
            return retained
        }
        if localEdit {loadedRevision=document.revision}
        else {
            // Undo and model-driven replacements edit the retained native text,
            // just like typing. Reloading it would discard all cached typography.
            let old=textView.string as NSString
            let paragraph=old.paragraphRange(for:edit.range)
            let start=max(0,paragraph.location-1),end=min(old.length,NSMaxRange(paragraph)+1)
            let affected=old.paragraphRange(for:NSRange(location:start,length:end-start))
            if old.length==prepared.sourceLayout.length {
                let aligned=layoutReplacementRange(expanding:affected)
                dirtyRange=dirtyRange.map{NSUnionRange($0,aligned)} ?? aligned
            }
            else {dirtyRange=NSRange(location:0,length:prepared.sourceLayout.length)}
            let replacement=document.source.string(in:NSRange(location:edit.range.location,length:edit.insertedLength))
            let replaceNativeText = {
                // MarkdownDocument owns the undo record for model-driven
                // changes. TextKit must not register a second "Typing" action
                // while mirroring that same replacement into retained native
                // storage, or the two records can share an event group.
                let undo=self.textView.undoManager
                let disablesNativeUndo=undo?.isUndoRegistrationEnabled == true
                if disablesNativeUndo {undo?.disableUndoRegistration()}
                defer {if disablesNativeUndo {undo?.enableUndoRegistration()}}
                self.nativeLayoutRevision=nil
                self.textView.textStorage!.replaceCharacters(in:edit.range,with:replacement)
                self.refreshCommentSourcePresentation(reflow:false,
                    paintRange:NSRange(location:edit.range.location,length:edit.insertedLength))
                if let fold=self.commentPresentation.hiddenRanges.first(where:{
                    NSIntersectionRange($0,NSRange(location:edit.range.location,length:max(1,edit.insertedLength))).length>0
                }) {
                    // The owned padding can begin on the preceding visible
                    // line. Regenerate the entire folded run so no separator
                    // keeps a cached paragraph-break action after a body edit.
                    let rope=self.document.source
                    let first=max(0,rope.line(at:fold.location)-1)
                    let last=min(rope.lineCount,rope.line(at:NSMaxRange(fold))+2)
                    self.textView.layoutManager!.invalidateGlyphs(forCharacterRange:rope.lines(first,last),changeInLength:0,actualCharacterRange:nil)
                }
                self.loadedRevision=self.document.revision
                self.textView.setSelectedRange(selection)
            }
            // Model-driven replacements and native typing use the same
            // viewport-preserving reflow. The preview separately follows the
            // semantic edit anchor; comment records need no special case.
            relayoutPreservingViewport(through:edit,preferredAnchor:editViewportAnchor) {
                replaceNativeText()
            }
            textView.setSelectedRange(selection)
        }
        refreshCommentSourcePresentation(reflow:!localEdit,
            paintRange:NSRange(location:edit.range.location,length:edit.insertedLength))
        #if DEBUG
        let commentPaintWork=TimingDiagnostics.shared.begin("source.edit.comment-paint")
        #endif
        if commentRanges.isEmpty,selectedCommentRange==nil,paintedCommentRanges.isEmpty {
            #if DEBUG
            TimingDiagnostics.shared.end(commentPaintWork,values:["revision":Double(document.revision),
                "skipped":1])
            #endif
            return
        }
        let cleared=clearInheritedCommentHighlight(around:edit)
        let changesLines=edit.range.length>0 || insertedText.contains("\n") || insertedText.contains("\r")
        applyCommentHighlights(repainting:cleared,rebuild:changesLines)
        #if DEBUG
        TimingDiagnostics.shared.end(commentPaintWork,values:["revision":Double(document.revision)])
        #endif
    }
    private func clearInheritedCommentHighlight(around edit:SourceEdit)->NSRange? {
        guard let manager=textView.layoutManager else{return nil}
        let length=textView.string.utf16.count
        let start=max(0,min(length,edit.range.location)-1)
        let end=min(length,edit.range.location+edit.insertedLength+1)
        guard end>start else{return nil}
        let cleared=NSRange(location:start,length:end-start)
        manager.removeTemporaryAttribute(.backgroundColor,
            forCharacterRange:cleared)
        return cleared
    }
    private func commentPaintRanges(_ range:NSRange)->[NSRange] {
        let length=document.source.count
        guard range.location>=0,range.location<=length else{return []}
        if range.length>0 {
            let clipped=NSIntersectionRange(NSRange(location:0,length:length),range)
            guard clipped.length>0 else{return []}
            // NSTextKit paints a background attached to a line terminator
            // through the line-fragment remainder. Excluding CR/LF code units
            // keeps comment yellow behind text instead of flashing to the
            // editor's right margin.
            let text=document.source.string as NSString
            var result=[NSRange](),start=clipped.location,cursor=clipped.location
            while cursor<NSMaxRange(clipped) {
                let unit=text.character(at:cursor)
                if unit==10 || unit==13 {
                    if cursor>start {result.append(NSRange(location:start,length:cursor-start))}
                    cursor += 1;start=cursor
                } else {cursor += 1}
            }
            if cursor>start {result.append(NSRange(location:start,length:cursor-start))}
            return result
        }
        if range.location<length {return [NSRange(location:range.location,length:1)]}
        if length>0 {return [NSRange(location:length-1,length:1)]}
        return []
    }
    private func mergedCommentPaintRanges(_ ranges:[NSRange])->[NSRange] {
        let ordered=ranges.filter{$0.length>0}.sorted {
            $0.location==$1.location ? $0.length<$1.length:$0.location<$1.location
        }
        var result=[NSRange]()
        for range in ordered {
            if let last=result.last,range.location<=NSMaxRange(last) {
                result[result.count-1]=NSUnionRange(last,range)
            } else {result.append(range)}
        }
        return result
    }
    func setCommentRanges(_ ranges:[NSRange]) {
        if ranges==commentRanges {applyCommentHighlights(rebuild:false);return}
        commentRanges=ranges;applyCommentHighlights()
    }
    func setSelectedCommentRange(_ range:NSRange?) {
        guard range != selectedCommentRange else{return}
        selectedCommentRange=range;applyCommentHighlights()
    }
    func setHoveredCommentRange(_ range:NSRange?) {
        guard range != hoveredCommentRange else{return}
        hoveredCommentRange=range;applyCommentHighlights()
    }
    fileprivate func commentOffset(at point:NSPoint)->Int? {
        guard bounds.contains(point),let manager=textView.layoutManager,
              let container=textView.textContainer,manager.numberOfGlyphs>0 else{return nil}
        let origin=textView.textContainerOrigin
        let local=NSPoint(x:point.x-origin.x,y:point.y-origin.y)
        let glyph=manager.glyphIndex(for:local,in:container,fractionOfDistanceThroughGlyph:nil)
        guard glyph<manager.numberOfGlyphs else{return nil}
        let rect=manager.boundingRect(forGlyphRange:NSRange(location:glyph,length:1),in:container)
            .offsetBy(dx:origin.x,dy:origin.y).insetBy(dx:-1,dy:-1)
        guard rect.contains(point) else{return nil}
        return manager.characterIndexForGlyph(at:glyph)
    }
    func commentPopoverAnchor(for requested:NSRange)->NSRect {
        let length=textView.string.utf16.count
        let location=min(max(0,requested.location),length)
        let range=NSIntersectionRange(NSRange(location:0,length:length),requested)
        let manager=textView.layoutManager!,container=textView.textContainer!
        let local:NSRect
        if range.length>0 {
            manager.ensureLayout(forCharacterRange:range)
            let glyphs=manager.glyphRange(forCharacterRange:range,actualCharacterRange:nil)
            local=manager.boundingRect(forGlyphRange:glyphs,in:container)
                .offsetBy(dx:textView.textContainerOrigin.x,dy:textView.textContainerOrigin.y)
        } else if length>0 {
            let character=min(location,length-1)
            manager.ensureLayout(forCharacterRange:NSRange(location:character,length:1))
            let glyph=manager.glyphIndexForCharacter(at:character)
            let line=manager.lineFragmentUsedRect(forGlyphAt:glyph,effectiveRange:nil)
            let x=location==length ? line.maxX:manager.location(forGlyphAt:glyph).x
            local=NSRect(x:textView.textContainerOrigin.x+x,y:textView.textContainerOrigin.y+line.minY,
                width:1,height:line.height)
        } else {
            local=NSRect(x:textView.textContainerOrigin.x,y:textView.textContainerOrigin.y,width:1,
                height:textView.font.map{manager.defaultLineHeight(for:$0)} ?? 16)
        }
        return textView.convert(local,to:self)
    }
    func setCommentRecordRanges(_ records:[NSRange]) {
        let length=document.source.count
        let next=records.filter{$0.location>=0 && NSMaxRange($0)<=length}.sorted{$0.location<$1.location}
        guard next != commentRecordRanges else{return}
        let removed=Set(commentRecordRanges).subtracting(next)
        for range in removed {
            let valid=NSIntersectionRange(range,documentRange)
            if valid.length>0 {textView.layoutManager!.removeTemporaryAttribute(.foregroundColor,forCharacterRange:valid)}
        }
        commentRecordRanges=next
        insertedCommentSourceRanges=insertedCommentSourceRanges.filter{next.contains($0.key)}
        refreshCommentSourcePresentation()
    }

    func insertedSourceRange(forCommentRecord record:NSRange)->NSRange? {
        insertedCommentSourceRanges[record]
    }

    private func refreshCommentSourcePresentation(reflow:Bool=true,paintRange:NSRange?=nil,
                                                  notifyViewport:Bool=true) {
        let folds:[NSRange]=showsCommentSource ? []:commentRecordRanges.compactMap {
            guard let canonical=MarkdownComments.standaloneSourceRange($0,in:document.source) else{return nil}
            return insertedCommentSourceRanges[$0] ?? canonical
        }
        var next=[NSRange]()
        for fold in folds {
            if let last=next.last,NSMaxRange(last)>=fold.location {next[next.count-1]=NSUnionRange(last,fold)}
            else {next.append(fold)}
        }
        let previous=commentPresentation.hiddenRanges
        commentPresentation.hiddenRanges=next
        let changed=Set(previous).symmetricDifference(next).sorted{$0.location<$1.location}
        let update = {
            for range in changed {
                let valid=NSIntersectionRange(range,self.documentRange)
                guard valid.length>0 else{continue}
                let rope=self.document.source
                let first=max(0,rope.line(at:valid.location)-1)
                let last=min(rope.lineCount,rope.line(at:NSMaxRange(valid))+2)
                self.textView.layoutManager!.invalidateGlyphs(forCharacterRange:rope.lines(first,last),changeInLength:0,actualCharacterRange:nil)
                self.invalidateLayout(in:valid)
                // Retain the layout between distant records when toggling all.
                if reflow {self.updateDimensions()}
            }
            self.paintCommentSource(in:paintRange)
        }
        if !changed.isEmpty,reflow {
            relayoutPreservingViewport(notifyViewport:notifyViewport,update)
        } else {update()}
    }

    private func paintCommentSource(in requested:NSRange?=nil) {
        let manager=textView.layoutManager!
        for record in commentRecordRanges {
            let range=requested.map{NSIntersectionRange($0,record)} ?? record
            guard range.length>0,NSMaxRange(range)<=document.source.count else{continue}
            manager.addTemporaryAttribute(.foregroundColor,value:NSColor.secondaryLabelColor,forCharacterRange:range)
        }
        // TextKit invalidates temporary attribute changes itself. Forcing
        // display of an offscreen margin also forces premature glyph layout.
        if requested == nil {textView.needsDisplay=true}
    }

    /// Native selections can include a zero-width run after the last visible
    /// character. Comment actions operate on visible boundary text, while the
    /// native selection remains atomic for ordinary selection and deletion.
    var commentSelection:NSRange? {
        let selected=selection
        guard selected.length>0 else{return selected}
        var start=selected.location,end=NSMaxRange(selected)
        if let hidden=commentPresentation.hiddenRange(at:start) {start=NSMaxRange(hidden)}
        if end>start,let hidden=commentPresentation.hiddenRange(at:end-1) {end=hidden.location}
        guard start<end else{return nil}
        return NSRange(location:start,length:end-start)
    }

    private func moveSelectionOutOfHiddenSource() {
        let current=selection
        let next=visibleSelection(current,from:current)
        if next != current {textView.setSelectedRange(next)}
    }

    fileprivate func moveAcrossHiddenSource(backwards:Bool)->Bool {
        guard selection.length==0 else{return false}
        let probe=backwards ? selection.location-1:selection.location
        guard let hidden=commentPresentation.hiddenRange(at:probe) else{return false}
        textView.setSelectedRange(NSRange(location:backwards ? hidden.location:NSMaxRange(hidden),length:0))
        return true
    }

    private func visibleSelection(_ proposed:NSRange,from old:NSRange)->NSRange {
        if proposed.length==0,let hidden=commentPresentation.hiddenRange(at:proposed.location) {
            let backwards=proposed.location<old.location ||
                (proposed.location==hidden.location && proposed.location==old.location)
            let offset=backwards ? hidden.location:NSMaxRange(hidden)
            return NSRange(location:offset,length:0)
        }
        var start=proposed.location,end=NSMaxRange(proposed)
        if let hidden=commentPresentation.hiddenRange(at:start) {start=hidden.location}
        if end>start,let hidden=commentPresentation.hiddenRange(at:end-1) {end=NSMaxRange(hidden)}
        return NSRange(location:start,length:end-start)
    }

    func textView(_ textView:NSTextView,willChangeSelectionFromCharacterRange oldSelectedCharRange:NSRange,
                  toCharacterRange newSelectedCharRange:NSRange)->NSRange {
        visibleSelection(newSelectedCharRange,from:oldSelectedCharRange)
    }

    private func applyCommentHighlights(repainting:NSRange?=nil,rebuild:Bool=true) {
        guard let manager=textView.layoutManager else{return}
        var semantic=commentRanges
        if let selectedCommentRange,!semantic.contains(selectedCommentRange) {semantic.append(selectedCommentRange)}
        if let hoveredCommentRange,!semantic.contains(hoveredCommentRange) {semantic.append(hoveredCommentRange)}
        let next:[NSRange]
        if rebuild {
            next=mergedCommentPaintRanges(semantic.flatMap(commentPaintRanges))
        } else {next=paintedCommentRanges}
        let length=textView.string.utf16.count
        let old=Set(paintedCommentRanges),fresh=Set(next)
        for range in old.subtracting(fresh) where NSMaxRange(range)<=length {
            #if DEBUG
            debugCommentHighlightMutations.append(range)
            #endif
            manager.removeTemporaryAttribute(.backgroundColor,forCharacterRange:range)
        }
        let color=NSColor.systemYellow.withAlphaComponent(0.28)
        for range in fresh.subtracting(old) where NSMaxRange(range)<=length {
            #if DEBUG
            debugCommentHighlightMutations.append(range)
            #endif
            manager.addTemporaryAttribute(.backgroundColor,value:color,forCharacterRange:range)
        }
        if let repainting {
            for range in fresh where NSIntersectionRange(range,repainting).length>0 &&
                                       NSMaxRange(range)<=length {
                manager.addTemporaryAttribute(.backgroundColor,value:color,forCharacterRange:range)
            }
        }
        // TextKit can discard an interior temporary run while repairing layout
        // around an edit without changing our logical range set. Walk its
        // effective runs inside each disjoint comment union and fill only the
        // holes; checking the union's first character misses inserted text.
        for range in fresh where range.length>0 && NSMaxRange(range)<=length {
            var cursor=range.location
            while cursor<NSMaxRange(range) {
                var effective=NSRange()
                let value=manager.temporaryAttribute(.backgroundColor,atCharacterIndex:cursor,
                    effectiveRange:&effective)
                var segment=NSIntersectionRange(range,effective)
                if segment.length==0 {segment=NSRange(location:cursor,length:1)}
                if value==nil {
                    #if DEBUG
                    debugCommentHighlightMutations.append(segment)
                    #endif
                    manager.addTemporaryAttribute(.backgroundColor,value:color,forCharacterRange:segment)
                }
                cursor=max(cursor+1,NSMaxRange(segment))
            }
        }
        for range in next {
            let boundary=NSMaxRange(range)
            guard boundary<length else{continue}
            manager.removeTemporaryAttribute(.backgroundColor,
                forCharacterRange:NSRange(location:boundary,length:1))
        }
        // Be explicit even if an older TextKit run or insertion inheritance
        // left color on a terminator. A newline background paints the unused
        // remainder of its line fragment.
        let text=document.source.string as NSString
        let newlineScopes=rebuild ? semantic:repainting.map{[$0]} ?? []
        for range in newlineScopes where range.length>0 {
            let clipped=NSIntersectionRange(NSRange(location:0,length:length),range)
            var cursor=clipped.location
            while cursor<NSMaxRange(clipped) {
                let unit=text.character(at:cursor)
                if unit==10 || unit==13 {
                    manager.removeTemporaryAttribute(.backgroundColor,
                        forCharacterRange:NSRange(location:cursor,length:1))
                }
                cursor += 1
            }
        }
        // Repaint the previous emphasis with the ordinary comment color, then
        // apply the new emphasis as a temporary TextKit background. Keeping
        // this inside TextKit gives scrolling, clipping and invalidation one
        // owner; the former post-draw outline could leave stale edge pixels.
        for range in emphasizedCommentPaintRanges where NSMaxRange(range)<=length {
            manager.removeTemporaryAttribute(.backgroundColor,forCharacterRange:range)
            manager.removeTemporaryAttribute(.markatoCommentBorderColor,forCharacterRange:range)
            for ordinary in next {
                let overlap=NSIntersectionRange(range,ordinary)
                if overlap.length>0 {
                    manager.addTemporaryAttribute(.backgroundColor,value:color,forCharacterRange:overlap)
                }
            }
        }
        let emphasized=mergedCommentPaintRanges(
            [selectedCommentRange,hoveredCommentRange].compactMap{$0}.flatMap(commentPaintRanges))
        let emphasisColor=NSColor(srgbRed:1,green:213.0/255.0,blue:79.0/255.0,alpha:0.42)
        let borderColor=NSColor.labelColor.withAlphaComponent(0.88)
        for range in emphasized where NSMaxRange(range)<=length {
            manager.addTemporaryAttribute(.backgroundColor,value:emphasisColor,forCharacterRange:range)
            manager.addTemporaryAttribute(.markatoCommentBorderColor,value:borderColor,
                forCharacterRange:range)
        }
        emphasizedCommentPaintRanges=emphasized
        paintedCommentRanges=next
    }
    func reconcilePreparedHighlights() {
        let applied=highlightedRanges
        highlightedRanges.removeAll(keepingCapacity:true)
        let valid=prepared.styleCoverage
        var cursor=0
        for range in applied {
            while cursor<valid.count,NSMaxRange(valid[cursor])<=range.location {cursor += 1}
            var i=cursor
            while i<valid.count,valid[i].location<NSMaxRange(range) {
                let overlap=NSIntersectionRange(range,valid[i])
                if overlap.length>0 {recordHighlightCoverage(overlap)}
                i += 1
            }
        }
    }
    func reveal(_ offset:Int,alignment:NavigationAlignment = .minimalReveal) {
        clearResizePin()
        endScrollGesture()
        let position=min(max(0,offset),document.source.count)
        let prefixEnd=position==document.source.count ? position:min(document.source.count,position+1)
        let hasEstimatedPrefix=prefixEnd>0 &&
            prepared.sourceLayout.hasEstimates(in:NSRange(location:0,length:prefixEnd))
        if hasEstimatedPrefix {
            // A semantic jump needs exact geometry only around its destination.
            // The retained prefix may remain estimated: subsequent prefix
            // corrections shift the target and the logical origin together.
            pendingNavigation=nil
            let localStart=position==document.source.count ? max(0,position-1024):position
            refineLayout(around:NSRange(location:localStart,
                length:max(1,min(1024,document.source.count-localStart))))
        }
        pendingNavigation=nil
        // Navigation is immediate, but its semantic destination and alignment
        // remain pinned until the retained prefix becomes exact. This keeps an
        // outline target or EOF fixed through later canvas-height correction.
        let request=NavigationRequest(offset:position,alignment:alignment)
        retainedNavigationPin=hasEstimatedPrefix ? request:nil
        performNavigation(request)
        scheduleLayoutCompletion()
    }
    private func performNavigation(_ request:NavigationRequest) {
        let position=request.offset
        if request.alignment == .minimalReveal {
            textView.setSelectedRange(NSRange(location:position,length:0))
        }
        var correctedDocumentExtent=false
        if position==document.source.count,position>0,
           let lastY=renderedVerticalPosition(for:position-1) {
            // TextKit's usedRect can temporarily under-report its last
            // noncontiguous line after incremental completion. EOF navigation
            // must be constrained by the actual last glyph, not that stale
            // canvas estimate.
            let required=lastY+(textView.layoutManager?.defaultLineHeight(
                for:textView.font ?? NSFont.monospacedSystemFont(ofSize:fontSize,weight:.regular)) ?? 0)+32
            if required>canvas.bounds.height+0.01 {
                setCanvasSize(width:scroll.contentSize.width,naturalHeight:required)
                geometryRevision += 1;correctedDocumentExtent=true
            }
        }
        changingLayout=true
        if position==0 {scroll.contentView.scroll(to:.zero)}
        else if position==document.source.count {scroll.contentView.scroll(to:NSPoint(x:0,y:max(0,canvas.bounds.height-scroll.contentSize.height)))}
        else if let y=renderedVerticalPosition(for:position) {
            let target=NSRect(x:textView.textContainerInset.width,y:y,width:1,height:1)
            switch request.alignment {
            case .minimalReveal,.passiveReveal:
                canvas.scrollToVisible(target.insetBy(dx:0,dy:-30))
            case .top:
                scroll.contentView.scroll(to:NSPoint(x:0,y:y))
            case .readingAnchor:
                let origin=ScrollLandmarks.viewportOrigin(for:Double(y),
                    sourceHeight:Double(canvas.bounds.height),
                    viewportHeight:Double(scroll.contentSize.height))
                scroll.contentView.scroll(to:NSPoint(x:0,y:CGFloat(origin)))
            }
        }
        scroll.reflectScrolledClipView(scroll.contentView);changingLayout=false
        if correctedDocumentExtent {geometryChanged?()}
        navigationRequested?(position)
        notifyViewport()
    }
    override func scrollWheel(with event:NSEvent) {scroll.scrollWheel(with:event)}
    private func clipBoundsDidChange() {
        guard let clip=scroll.contentView as? SourceClipView,
              let session=resizeSession,session.protectsViewport,
              abs(clip.bounds.minY-session.sourceOrigin)>0.5 else {
            notifyViewport(scrolling:true);return
        }
        traceResize("source.clipDrift")
        clip.setBoundsOrigin(NSPoint(x:clip.bounds.minX,y:session.sourceOrigin))
        scroll.reflectScrolledClipView(clip)
        notifyViewport()
    }
    private func notifyViewport(scrolling:Bool=false) {
        guard !changingLayout,!localEdit,nativeLayoutRevision==nil else{return}
        refineLayout(around:visibleSourceRange)
        // NSClipView minimizes invalidation when its origin changes. That is
        // normally desirable, but a simultaneous TextKit reflow means copied
        // rows no longer describe the geometry now under the clip. Explicitly
        // repaint only the visible source rectangle so the displayed top and
        // the anchor used for resize synchronization cannot diverge.
        let clip=scroll.contentView.bounds
        if !scrolling || resizeSession != nil || dirtyRange != nil ||
            lastViewportGeometry != geometryRevision || lastViewportSize != clip.size {
            textView.setNeedsDisplay(textView.convert(clip,from:canvas))
        }
        lastViewportGeometry=geometryRevision
        lastViewportSize=clip.size
        viewportChanged?(visibleSourceRange)
    }
    func textView(_ textView:NSTextView,shouldChangeTextIn range:NSRange,replacementString:String?)->Bool {
        // A collapsed record is atomic: boundary deletion skips it, while a
        // selection spanning complete records can delete the selected passage.
        if !changingLayout {
            for hidden in commentPresentation.hiddenRanges {
                let overlaps=NSIntersectionRange(range,hidden).length>0
                let insertsInside=range.length==0 && range.location>hidden.location && range.location<NSMaxRange(hidden)
                if insertsInside || (overlaps && (selection.length==0 || range.location>hidden.location || NSMaxRange(range)<NSMaxRange(hidden))) {
                    let offset=range.location<selection.location ? hidden.location:NSMaxRange(hidden)
                    textView.setSelectedRange(NSRange(location:offset,length:0))
                    return false
                }
            }
        }
        // Mark geometry unavailable before AppKit begins its character batch.
        if !changingLayout {
            nativeLayoutRevision=document.revision
            proposedNativeEdit=(range,replacementString ?? "")
            let capture=captureResizeAnchor()
            pendingEditViewport=(capture.offset,capture.displacement,capture.origin)
        }
        return true
    }
    func textStorage(_ storage:NSTextStorage,didProcessEditing mask:NSTextStorageEditActions,range editedRange:NSRange,changeInLength delta:Int) {
        guard !changingLayout,mask.contains(.editedCharacters) else{return}
        // An edit is a new synchronization event, not continuation of a resize.
        clearResizePin()
        precondition(document.source.count==storage.length-delta)
        let proposal=proposedNativeEdit;proposedNativeEdit=nil
        let original:NSRange,replacement:String
        if let proposal,
           proposal.range.location>=0,NSMaxRange(proposal.range)<=document.source.count,
           proposal.replacement.utf16.count-proposal.range.length==delta {
            let inserted=NSRange(location:proposal.range.location,length:proposal.replacement.utf16.count)
            if NSMaxRange(inserted)<=storage.length,
               (storage.string as NSString).substring(with:inserted)==proposal.replacement {
                original=proposal.range;replacement=proposal.replacement
            } else {
                original=NSRange(location:editedRange.location,length:editedRange.length-delta)
                replacement=(storage.string as NSString).substring(with:editedRange)
            }
        } else {
            // IME transactions can bypass or supersede a delegate proposal.
            // Their processed character range remains the authoritative
            // fallback once its length is reconciled with the reported delta.
            original=NSRange(location:editedRange.location,length:editedRange.length-delta)
            replacement=(storage.string as NSString).substring(with:editedRange)
        }
        nativeLayoutRevision=document.revision+1
        invalidateLayout(in:original)
        if var pin=pendingEditViewport {
            pin.offset=transformedViewportOffset(pin.offset,
                through:SourceEdit(range:original,insertedLength:replacement.utf16.count))
            pendingEditViewport=pin
        }
        localEdit=true;document.replace(original,with:replacement);localEdit=false
        DispatchQueue.main.async { [weak self] in self?.finishNativeLayout()}
    }
    private func finishNativeLayout() {
        guard let revision=nativeLayoutRevision,revision==document.revision,!changingLayout else{return}
        let pin=pendingEditViewport;pendingEditViewport=nil
        changingLayout=true;scroll.frame=bounds;updateDimensions();changingLayout=false
        if let pin,let y=renderedVerticalPosition(for:pin.offset) {
            let origin=max(0,y+pin.displacement)
            scroll.contentView.scroll(to:NSPoint(x:0,y:origin))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        nativeLayoutRevision=nil
        needsLayout=true
        geometryChanged?();notifyViewport();applyDeferredHighlights()
    }
    func textViewDidChangeSelection(_ notification:Notification) {
        if selection.length>0 {textSelected?()}
        // AppKit can announce selection inside a still-open native text batch.
        DispatchQueue.main.async { [weak self] in self?.notifyViewport() }
    }
    fileprivate func finishCursorMovement(fromRevision revision:Int,selection:NSRange,
                                           viewportOrigin origin:CGFloat) {
        DispatchQueue.main.async { [weak self] in
            self?.finishCursorMovementCheck(revision:revision,selection:selection,
                viewportOrigin:origin,remaining:3)
        }
    }
    private func finishCursorMovementCheck(revision:Int,selection:NSRange,
                                            viewportOrigin origin:CGFloat,remaining:Int) {
        guard document.revision==revision,textView.selectedRange() != selection else{return}
        if abs(viewportOrigin-origin)>0.5 {
            // A selection change is inert while it remains visible. If AppKit
            // had to scroll the source to reveal the new insertion point, that
            // is explicit navigation and resumes ordinary golden-ratio sync.
            sourceNavigationIntent?();notifyViewport()
        } else if remaining>0 {
            // TextKit may reveal the insertion point one run-loop turn after
            // announcing its selection change.
            DispatchQueue.main.asyncAfter(deadline:.now()+0.005) { [weak self] in
                self?.finishCursorMovementCheck(revision:revision,selection:selection,
                    viewportOrigin:origin,remaining:remaining-1)
            }
        }
    }
    func hasAppliedHighlights(in range:NSRange)->Bool {
        highlightRevision==document.revision && highlightedRanges.contains{ $0.location<=range.location && NSMaxRange($0)>=NSMaxRange(range) }
    }
    /// Only uncovered native attributes need applying after a prepared revision.
    func unappliedHighlightRanges(in requested:NSRange)->[NSRange] {
        let range=NSIntersectionRange(documentRange,requested)
        guard range.length>0 else{return []}
        guard highlightRevision==document.revision else{return [range]}
        var cursor=range.location,result=[NSRange]()
        for covered in highlightedRanges {
            if NSMaxRange(covered)<=cursor {continue}
            if covered.location>=NSMaxRange(range) {break}
            if covered.location>cursor {result.append(NSRange(location:cursor,length:covered.location-cursor))}
            cursor=max(cursor,min(NSMaxRange(range),NSMaxRange(covered)))
        }
        if cursor<NSMaxRange(range) {result.append(NSRange(location:cursor,length:NSMaxRange(range)-cursor))}
        return result
    }
    private func recordHighlightCoverage(_ range:NSRange) {
        var union=range,result=[NSRange]()
        for existing in highlightedRanges {
            if NSMaxRange(existing)<union.location || existing.location>NSMaxRange(union) {result.append(existing)}
            else {union=NSUnionRange(union,existing)}
        }
        result.append(union);highlightedRanges=result.sorted{$0.location<$1.location}
    }
    private func applyDeferredHighlights() {
        guard !isScrolling,!localEdit,!textView.hasMarkedText(),nativeLayoutRevision==nil else{return}
        let pending=deferredHighlights;deferredHighlights.removeAll()
        applyHighlightBatch(pending.filter{$0.0==document.revision}.map{($0.1,$0.2)})
    }
    var isAwaitingInitialHighlights:Bool {!initialStylesReady}
    func applyInitialHighlights(_ spans:[SyntaxSpan],in range:NSRange) {
        initialStylesReady=true
        applyHighlightBatch([(spans,range)])
        let width=max(1,scroll.contentSize.width-32)
        seedEstimatedLayout(width:width)
        let rope=document.source
        // A fixed number of logical lines bounds first-view work while covering
        // several screens. Exact lines replace the estimate in the same tree.
        dirtyRange=rope.lines(0,min(rope.lineCount,80))
        relayoutPreservingViewport {}
        scroll.autohidesScrollers=true
    }
    func applyHighlights(_ spans:[SyntaxSpan],in requestedRange:NSRange) {
        // Syntax colors are temporary layout-manager attributes and cannot
        // change glyph metrics. Apply them while scrolling so the newly visible
        // source does not remain unpainted until the gesture ends. Native text
        // transactions still defer them because their coordinates are unstable.
        if textView.hasMarkedText() || nativeLayoutRevision != nil {
            deferredHighlights.append((document.revision,spans,requestedRange));return
        }
        applyHighlightBatch([(spans,requestedRange)])
    }
    private func applyHighlightBatch(_ batches:[([SyntaxSpan],NSRange)]) {
        var changes=[([SyntaxSpan],NSRange)]()
        for (spans,range) in batches {
            // An edit cuts only its replaced interval out of highlightCoverage.
            // Keep the attributes on both retained sides and apply Comrak's
            // result only to the resulting gap. Reapplying the whole visible
            // margin invalidates TextKit's otherwise-retained suffix layout.
            for covered in unappliedHighlightRanges(in:range) {
                recordHighlightCoverage(covered)
                changes.append((spans,covered))
            }
        }
        guard !changes.isEmpty else{return}
        #if DEBUG
        let work=TimingDiagnostics.shared.begin("source.highlight")
        defer {TimingDiagnostics.shared.end(work,values:["spans":Double(changes.reduce(0){$0+$1.0.count}),"batches":Double(changes.count)])}
        #endif
        // Temporary layout-manager attributes are paint annotations. Unlike
        // NSTextStorage attribute edits, they never invalidate glyph metrics.
        let manager=textView.layoutManager!
        for (spans,covered) in changes {
            manager.removeTemporaryAttribute(.foregroundColor,forCharacterRange:covered)
            for span in spans {
                let range=NSIntersectionRange(covered,span.range)
                guard range.length>0,let color=syntaxColor(span.kind) else{continue}
                manager.addTemporaryAttribute(.foregroundColor,value:color,forCharacterRange:range)
            }
            paintCommentSource(in:covered)
        }
    }
}
