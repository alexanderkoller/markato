#if DEBUG
import AppKit
import Darwin
import HTMLPreview
import MarkdownCore
import PDFKit

/// Runs against an actual window and TextKit network, without modifying user documents.
@MainActor enum IntegrationCheck {
    // Document windows and their queued AppKit callbacks may outlive a check.
    // Keep isolated fixtures alive until the native test process exits.
    private static var fixtureDocuments=[MarkdownDocument]()
    private final class HeightTestScrollSource:ScrollSource {
        var contentRevision:Int
        var hasMeasuredLayout=true
        var geometryRevision=0
        var viewportOrigin:CGFloat
        var contentHeight:CGFloat=1800
        let sourceLength=42
        let verticalLineScroll:CGFloat=10
        var visibleSourceRange:NSRange {
            let location=min(sourceLength-1,max(0,Int(viewportOrigin/contentHeight*CGFloat(sourceLength))))
            return NSRange(location:location,length:1)
        }
        var alignmentAnchor:Int {visibleSourceRange.location}
        init(revision:Int,origin:CGFloat) {contentRevision=revision;viewportOrigin=origin}
        func verticalPosition(for offset:Int)->CGFloat? {
            CGFloat(offset)/CGFloat(sourceLength)*contentHeight
        }
        func alignmentVerticalPosition(for offset:Int)->CGFloat? {verticalPosition(for:offset)}
    }
    /// Drives the production live-resize lifecycle from a real AppKit drag
    /// event stream without requiring accessibility/UI-automation privileges.
    @MainActor private final class WindowResizeGestureTarget {
        let window:NSWindow
        let begin:()->Void,end:()->Void
        init(window:NSWindow,begin:@escaping()->Void,end:@escaping()->Void) {
            self.window=window;self.begin=begin;self.end=end
        }
        func mouseDown(with event:NSEvent) {
            let start=event.locationInWindow,size=window.contentLayoutRect.size
            begin();defer{end()}
            while let next=window.nextEvent(matching:[.leftMouseDragged,.leftMouseUp]) {
                if next.type == .leftMouseUp {return}
                let delta=next.locationInWindow.x-start.x
                window.setContentSize(NSSize(width:max(640,size.width+delta),height:size.height))
                window.contentView?.layoutSubtreeIfNeeded();window.displayIfNeeded()
            }
        }
    }
    private static func check(_ condition:@autoclosure()->Bool,_ message:String) {
        if !condition() { fail(message) }
    }
    private static func fail(_ message:String)->Never {
        FileHandle.standardError.write(Data("INTEGRATION FAILED: \(message)\n".utf8))
        fflush(nil);_exit(EXIT_FAILURE)
    }
    private static func memorySnapshot()->(resident:UInt64,footprint:UInt64,peak:UInt64) {
        var basic=mach_task_basic_info_data_t()
        var basicCount=mach_msg_type_number_t(MemoryLayout.size(ofValue:basic)/MemoryLayout<natural_t>.size)
        let basicResult=withUnsafeMutablePointer(to:&basic) {pointer in
            pointer.withMemoryRebound(to:integer_t.self,capacity:Int(basicCount)) {
                task_info(mach_task_self_,task_flavor_t(MACH_TASK_BASIC_INFO),$0,&basicCount)
            }
        }
        var vm=task_vm_info_data_t()
        var vmCount=mach_msg_type_number_t(MemoryLayout.size(ofValue:vm)/MemoryLayout<natural_t>.size)
        let vmResult=withUnsafeMutablePointer(to:&vm) {pointer in
            pointer.withMemoryRebound(to:integer_t.self,capacity:Int(vmCount)) {
                task_info(mach_task_self_,task_flavor_t(TASK_VM_INFO),$0,&vmCount)
            }
        }
        var usage=rusage();getrusage(RUSAGE_SELF,&usage)
        return (basicResult==KERN_SUCCESS ? UInt64(basic.resident_size):0,
            vmResult==KERN_SUCCESS ? UInt64(vm.phys_footprint):0,UInt64(usage.ru_maxrss))
    }
    private struct PixelCapture {
        let width:Int,height:Int,bytes:Data,png:Data,inkRows:[Int]
    }
    private static func capture(_ view:NSView,rect:NSRect? = nil)->PixelCapture {
        let region=rect ?? view.bounds
        guard let rep=view.bitmapImageRepForCachingDisplay(in:region) else {
            fail("Could not allocate visual resize capture")
        }
        view.cacheDisplay(in:region,to:rep)
        guard let pointer=rep.bitmapData,
              let png=rep.representation(using:.png,properties:[:]) else {
            fail("Could not encode visual resize capture")
        }
        // A vertical ink profile is insensitive to harmless color/antialias
        // repaint differences but makes even a one-line viewport jump obvious.
        // Sample every fourth horizontal pixel to keep the native integration
        // check cheap at Retina resolutions.
        var inkRows=[Int](repeating:0,count:rep.pixelsHigh)
        for y in 0..<rep.pixelsHigh {
            var ink=0
            for x in stride(from:0,to:rep.pixelsWide,by:4) {
                guard let color=rep.colorAt(x:x,y:y)?.usingColorSpace(.deviceRGB) else{continue}
                let luminance=0.2126*color.redComponent+0.7152*color.greenComponent+0.0722*color.blueComponent
                if color.alphaComponent>0.1 && luminance<0.86 {ink += 1}
            }
            inkRows[y]=ink
        }
        return PixelCapture(width:rep.pixelsWide,height:rep.pixelsHigh,
            bytes:Data(bytes:pointer,count:rep.bytesPerRow*rep.pixelsHigh),png:png,inkRows:inkRows)
    }
    private static func click(_ view:HTMLPreviewView,selector:String)->Bool {
        guard let rect=view.debugRect(selector),let window=view.window else{return false}
        let location=view.convert(NSPoint(x:rect.midX,y:rect.midY),to:nil)
        guard let down=NSEvent.mouseEvent(with:.leftMouseDown,location:location,modifierFlags:[],timestamp:0,
                  windowNumber:window.windowNumber,context:nil,eventNumber:0,clickCount:1,pressure:1),
              let up=NSEvent.mouseEvent(with:.leftMouseUp,location:location,modifierFlags:[],timestamp:0.01,
                  windowNumber:window.windowNumber,context:nil,eventNumber:0,clickCount:1,pressure:0) else{return false}
        view.mouseDown(with:down);view.mouseUp(with:up);return true
    }
    private static func moveMouse(_ view:HTMLPreviewView,to point:NSPoint)->Bool {
        guard let window=view.window else{return false}
        let location=view.convert(point,to:nil)
        guard let event=NSEvent.mouseEvent(with:.mouseMoved,location:location,modifierFlags:[],
            timestamp:0,windowNumber:window.windowNumber,context:nil,eventNumber:0,
            clickCount:0,pressure:0) else{return false}
        view.mouseMoved(with:event);return true
    }
    private static func moveMouse(_ view:HTMLPreviewView,selector:String)->Bool {
        guard let rect=view.debugRect(selector) else{return false}
        return moveMouse(view,to:NSPoint(x:rect.midX,y:rect.midY))
    }
    private static func clickSource(_ view:SourceTextView,at point:NSPoint)->Bool {
        guard let window=view.window else{return false}
        let location=view.convert(point,to:nil)
        guard let down=NSEvent.mouseEvent(with:.leftMouseDown,location:location,modifierFlags:[],timestamp:0,
                  windowNumber:window.windowNumber,context:nil,eventNumber:0,clickCount:1,pressure:1),
              let up=NSEvent.mouseEvent(with:.leftMouseUp,location:location,modifierFlags:[],timestamp:0.01,
                  windowNumber:window.windowNumber,context:nil,eventNumber:0,clickCount:1,pressure:0) else{return false}
        NSApp.postEvent(up,atStart:true)
        view.mouseDown(with:down)
        return true
    }
    private static func scrollWheelEvent(units:CGScrollEventUnit,delta:Int32)->NSEvent? {
        guard let event=CGEvent(scrollWheelEvent2Source:nil,units:units,wheelCount:1,
            wheel1:delta,wheel2:0,wheel3:0) else{return nil}
        return NSEvent(cgEvent:event)
    }
    private static func arrowKeyEvent(_ keyCode:UInt16,character:unichar,
                                      window:NSWindow)->NSEvent? {
        guard let scalar=UnicodeScalar(character) else{return nil}
        let text=String(Character(scalar))
        return NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,
            windowNumber:window.windowNumber,context:nil,characters:text,
            charactersIgnoringModifiers:text,isARepeat:false,keyCode:keyCode)
    }
    private static func visualVerticalShift(_ before:PixelCapture,_ after:PixelCapture,maxShift:Int=160)->Int? {
        guard before.width==after.width,before.height==after.height,before.inkRows.count==after.inkRows.count else{return nil}
        var best:(shift:Int,error:Double)?
        for shift in -maxShift...maxShift {
            let start=max(12,-shift+12),end=min(before.height-12,after.height-shift-12)
            guard end>start else{continue}
            var error=0.0,weight=0.0
            for y in start..<end {
                let a=before.inkRows[y],b=after.inkRows[y+shift]
                error += Double(abs(a-b));weight += Double(max(1,a+b))
            }
            let normalized=error/weight
            if best == nil || normalized<best!.error {best=(shift,normalized)}
        }
        return best?.shift
    }
    private static var visualResizeOutput:String? {
        CommandLine.arguments.first(where:{$0.hasPrefix("--visual-resize-output=")}).map {
            String($0.dropFirst("--visual-resize-output=".count))
        }
    }
    private static var commentsScreenshotOutput:String? {
        CommandLine.arguments.first(where:{$0.hasPrefix("--comments-screenshot-output=")}).map {
            String($0.dropFirst("--comments-screenshot-output=".count))
        }
    }
    private static func writeVisualCapture(_ capture:PixelCapture,suffix:String) {
        guard let base=visualResizeOutput else{return}
        try? capture.png.write(to:URL(fileURLWithPath:"\(base)-\(suffix).png"))
    }
    static func run(_ document:MarkdownDocument) {
        guard let controller=document.windowControllers.first as? EditorWindowController else {fail("Missing editor window")}
        check(!MarkdownDocument.autosavesInPlace,"Markdown documents must require an explicit save")
        check(controller.window?.isRestorable == false,"Document windows must not be restored across launches")
        guard let sampleURL=Bundle.main.url(forResource:"Example",withExtension:"md") else{fail("Missing example document")}
        var restorationRefused=false
        NSDocumentController.shared.reopenDocument(for:sampleURL,withContentsOf:sampleURL,display:false) {restored,_,error in
            restorationRefused = restored == nil && (error as? NSError)?.code == NSUserCancelledError
        }
        check(restorationRefused,"The document controller must refuse saved-state document restoration")
        check(DocumentOpenOrigin.inApplication.animationBehavior == .none
                && !DocumentOpenOrigin.inApplication.displaysWhileOpening,
            "File Open must suppress animation before presenting its document window")
        check(DocumentOpenOrigin.external.animationBehavior == .default
                && DocumentOpenOrigin.external.displaysWhileOpening,
            "Finder document requests must retain AppKit's default window animation")
        let openItem=NSApp.mainMenu?.item(withTitle:"File")?.submenu?.item(withTitle:"Open…")
        check(openItem?.action == #selector(AppDelegate.openDocument(_:)) && openItem?.target === NSApp.delegate,
            "File Open must route through the in-application presentation path")
        let recentItem=NSApp.mainMenu?.item(withTitle:"File")?.submenu?.item(withTitle:"Open Recent")
        let recentMenu=recentItem?.submenu
        check(recentMenu?.delegate === NSApp.delegate,
            "Open Recent must be maintained by Markato's controlled presentation path")
        check(recentMenu?.items.last?.action == #selector(NSDocumentController.clearRecentDocuments(_:))
                && recentMenu?.items.last?.target === NSDocumentController.shared,
            "Open Recent must provide the standard Clear Menu action")
        if CommandLine.arguments.contains("--integration-empty-edits") {
            verifyEmptyDocumentEdits(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-highlighting") {
            verifyHighlighting(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-links") {
            verifyLinks(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-horizontal-wheel") {
            verifyHorizontalWheel(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-mermaid") {
            verifyMermaid(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-layout-index") {
            verifyLayoutIndex();return
        }
        if CommandLine.arguments.contains("--integration-outline") {
            verifyOutline(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-comment-boundary") {
            verifyCommentBoundary(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-comment-source") {
            verifyCommentSource();return
        }
        if CommandLine.arguments.contains("--integration-comments") {
            verifyComments(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-block-comment-anchor") {
            verifyBlockCommentAnchorEditing(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-inline-comment-anchor") {
            verifyInlineCommentAnchorEditing(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-comment-markup-anchor") {
            verifyCommentMarkupAnchorEditing(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-comment-edit-stability") {
            verifyCommentEditStability(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-comment-overlap-sequence") {
            verifyCommentOverlapSequence(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-comment-overlap-paint") {
            verifyCommentOverlapPaint(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-comment-separator-edit") {
            verifyCommentSeparatorEdit(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-comment-source-fold") {
            verifyCommentSourceFoldEditing(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-comment-compact-migration") {
            verifyCommentCompactMigration(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-paragraph-edit-stability") {
            verifyParagraphEditStability(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-height-stability") {
            verifyAsyncHeightStability(controller);return
        }
        if CommandLine.arguments.contains("--integration-delayed-image-stability") {
            verifySampleDelayedImageStability(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-delayed-image-bottom") {
            verifySampleDelayedImageBottom(controller,document:document,clickBeforeEnd:true);return
        }
        if CommandLine.arguments.contains("--integration-delayed-image-bottom-untouched") {
            verifySampleDelayedImageBottom(controller,document:document,clickBeforeEnd:false);return
        }
        if CommandLine.arguments.contains("--integration-source-end-navigation") {
            verifySourceEndNavigation(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-render-ahead") {
            verifyRenderAhead(controller);return
        }
        if CommandLine.arguments.contains("--integration-scroll-throughput") {
            verifyScrollThroughput(controller);return
        }
        if CommandLine.arguments.contains("--integration-preview-scrollbar") {
            verifyPreviewScrollbar(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-preview-scroll") {
            verifyPreviewWindowScrolling(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-preview-rewrap") {
            verifyPreviewRewrap(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-large-profile") {
            profileLargeDocument(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-typing-profile") {
            profileTypingLatency(controller,document:document);return
        }
        if CommandLine.arguments.contains("--integration-preview-jump") {
            let started=DispatchTime.now().uptimeNanoseconds
            func awaitComplete(_ remaining:Int) {
                guard remaining>0 else{fail("Complete preview did not become ready: \(controller.preview.debugGeometry())")}
                guard controller.hasPreparedDocument,controller.hasMeasuredPreviewDocument,
                      controller.preview.lastRevision==document.revision else {
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.001){awaitComplete(remaining-1)};return
                }
                let positions=[0,document.source.count/4,document.source.count/2,
                    document.source.count*3/4,document.source.count]
                func jump(_ index:Int) {
                    guard index<positions.count else {
                        print("PREVIEW JUMP READY: \(Double(DispatchTime.now().uptimeNanoseconds-started)/1e6) ms, fullCache=\(controller.hasPreparedDocument), \(controller.preview.debugGeometry())")
                        try? TimingDiagnostics.shared.snapshot().json().write(to:URL(fileURLWithPath:"/private/tmp/markato-preview-jump-timings.json"))
                        fflush(nil);_exit(EXIT_SUCCESS)
                    }
                    let frame=controller.preview.committedFrameID
                    controller.source.reveal(positions[index],alignment:index==0 ? .top:.minimalReveal)
                    func awaitJump(_ remaining:Int) {
                        guard remaining>0 else{fail("Bounded jump did not settle: \(controller.preview.debugGeometry())")}
                        let reusedMountedWindow=controller.preview.committedFrameID==frame &&
                            controller.preview.debugScrollMapError.map{abs($0)<0.01}==true
                        if controller.preview.coversSourceViewport && !controller.preview.hasPendingPresentation &&
                           (positions[index]==0 || controller.preview.committedFrameID>frame || reusedMountedWindow) {
                            check(!controller.preview.displaysCompleteDocument,
                                "A deep jump mounted a document-sized DOM")
                            check(!controller.preview.isShowingLoadingState,
                                "A deep jump exposed Loading preview after background measurement")
                            DispatchQueue.main.asyncAfter(deadline:.now()+0.01){jump(index+1)}
                        } else {DispatchQueue.main.asyncAfter(deadline:.now()+0.001){awaitJump(remaining-1)}}
                    }
                    awaitJump(30_000)
                }
                jump(0)
            }
            awaitComplete(3000);return
        }
        verifyUltralightPreview(controller,document:document)
    }

    private static func profileTypingLatency(_ controller:EditorWindowController,
        document:MarkdownDocument) {
        let preview=controller.preview,source=controller.source
        var serial=[Double]()
        func wait(_ remaining:Int,_ ready:@escaping()->Bool,_ failure:String,
            _ completion:@escaping()->Void) {
            guard remaining>0 else{fail("\(failure): \(preview.debugGeometry())")}
            if ready(){completion()}
            else {DispatchQueue.main.asyncAfter(deadline:.now()+0.001) {
                wait(remaining-1,ready,failure,completion)
            }}
        }
        func finish(_ burstMs:Double,burstInsertionMs:Double) {
            let sorted=serial.sorted()
            func percentile(_ value:Double)->Double {
                sorted[min(sorted.count-1,Int(Double(sorted.count-1)*value))]
            }
            let result:[String:Any]=[
                "status":"complete","serialCount":serial.count,
                "serialMedianMs":percentile(0.5),"serialP95Ms":percentile(0.95),
                "serialMaxMs":sorted.last!,"burstMs":burstMs,
                "burstInsertionMs":burstInsertionMs,
                "finalRevision":document.revision
            ]
            try? TimingDiagnostics.shared.snapshot().json().write(
                to:URL(fileURLWithPath:"/private/tmp/markato-typing-profile-timings.json"))
            let data=try! JSONSerialization.data(withJSONObject:result,options:[.sortedKeys])
            print(String(data:data,encoding:.utf8)!);fflush(nil);_exit(EXIT_SUCCESS)
        }
        func burst() {
            let characters=Array(" burstpreview")
            source.textView.insertText(String(characters[0]),replacementRange:source.textView.selectedRange())
            wait(1_000,{preview.isRenderingPresentation || preview.previewView.hasUncommittedPresentation},
                "Burst rendering did not start") {
                let started=DispatchTime.now().uptimeNanoseconds
                for character in characters.dropFirst() {
                    source.textView.insertText(String(character),replacementRange:source.textView.selectedRange())
                }
                let insertionMs=Double(DispatchTime.now().uptimeNanoseconds-started)/1_000_000
                let revision=document.revision
                wait(1_000,{preview.lastRevision==revision},"Burst did not reach the preview") {
                    finish(Double(DispatchTime.now().uptimeNanoseconds-started)/1_000_000,
                        burstInsertionMs:insertionMs)
                }
            }
        }
        let characters=Array(repeating:Character("x"),count:40)
        func type(_ index:Int) {
            guard index<characters.count else {burst();return}
            let started=DispatchTime.now().uptimeNanoseconds
            source.textView.insertText(String(characters[index]),replacementRange:source.textView.selectedRange())
            let revision=document.revision
            wait(1_000,{preview.lastRevision==revision},"Serial edit did not reach the preview") {
                serial.append(Double(DispatchTime.now().uptimeNanoseconds-started)/1_000_000)
                DispatchQueue.main.asyncAfter(deadline:.now()+0.01){type(index+1)}
            }
        }
        wait(12_000,{controller.hasPreparedDocument && controller.hasMeasuredPreviewDocument
                && preview.lastRevision==document.revision && !preview.hasPendingPresentation},
            "Typing profile did not settle") {
            source.reveal(document.source.count,alignment:.minimalReveal)
            source.textView.setSelectedRange(NSRange(location:document.source.count,length:0))
            type(0)
        }
    }

    private static func profileLargeDocument(_ controller:EditorWindowController,
        document:MarkdownDocument) {
        let started=DispatchTime.now().uptimeNanoseconds
        func elapsedMs()->Double {
            Double(DispatchTime.now().uptimeNanoseconds-started)/1_000_000
        }
        func wait(_ remaining:Int,_ ready:@escaping()->Bool,_ failure:String,
            _ completion:@escaping()->Void) {
            guard remaining>0 else{fail("\(failure): \(controller.preview.debugGeometry())")}
            if ready(){completion()}
            else {DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                wait(remaining-1,ready,failure,completion)
            }}
        }
        wait(12_000,{controller.hasPreparedViewport},"Large document first viewport did not become ready") {
            let firstVisible=elapsedMs()
            wait(12_000,{controller.hasPreparedDocument},"Large document fragments did not finish") {
                let prepared=elapsedMs()
                profileJumps(controller,document:document) {coldJumps in
                    profileScrolling(controller) {coldScroll in
                        wait(18_000,{controller.hasMeasuredPreviewDocument},
                            "Large document geometry did not finish") {
                            let measured=elapsedMs()
                            profileJumps(controller,document:document) {warmJumps in
                                profileScrolling(controller) {warmScroll in
                                    wait(3_000,{!controller.preview.hasPendingPresentation},
                                        "Large document final presentation did not settle") {
                                        let memory=memorySnapshot()
                                        let result:[String:Any]=[
                                            "status":"complete","documentCharacters":document.source.count,
                                            "firstVisibleMs":firstVisible,"fragmentsReadyMs":prepared,
                                            "geometryReadyMs":measured,"coldNavigationMs":coldJumps,
                                            "warmNavigationMs":warmJumps,"coldScroll":coldScroll,
                                            "warmScroll":warmScroll,
                                            "residentBytes":memory.resident,
                                            "physicalFootprintBytes":memory.footprint,
                                            "peakResidentBytes":memory.peak,
                                            "mountedBlocks":controller.preview.preparedFragmentCount,
                                            "cachedBlocks":controller.cachedBlockCount,
                                            "cachedByteCost":controller.cachedByteCost,
                                            "preview":controller.preview.debugGeometry()
                                        ]
                                        let data=try! JSONSerialization.data(withJSONObject:result,options:[.sortedKeys])
                                        print(String(data:data,encoding:.utf8)!);fflush(nil);_exit(EXIT_SUCCESS)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private static func profileJumps(_ controller:EditorWindowController,document:MarkdownDocument,
        completion:@escaping([Double])->Void) {
        let positions=[document.source.count/4,document.source.count/2,
            document.source.count*3/4,document.source.count,0]
        func jump(_ index:Int,_ samples:[Double]) {
            guard index<positions.count else{completion(samples);return}
            let start=DispatchTime.now().uptimeNanoseconds,frame=controller.preview.committedFrameID
            controller.source.reveal(positions[index],alignment:.top)
            func wait(_ remaining:Int) {
                guard remaining>0 else{fail("Profile jump did not publish: \(controller.preview.debugGeometry())")}
                if controller.preview.coversSourceViewport && !controller.preview.hasPendingPresentation &&
                   controller.preview.committedFrameID>frame {
                    let duration=Double(DispatchTime.now().uptimeNanoseconds-start)/1_000_000
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.02){jump(index+1,samples+[duration])}
                } else {DispatchQueue.main.asyncAfter(deadline:.now()+0.001){wait(remaining-1)}}
            }
            wait(30_000)
        }
        jump(0,[])
    }

    private static func profileScrolling(_ controller:EditorWindowController,
        completion:@escaping([String:Any])->Void) {
        let preview=controller.preview,source=controller.source
        var publications=[UInt64](),draws=[UInt64]()
        preview.previewView.debugScrollPublished={_ in publications.append(DispatchTime.now().uptimeNanoseconds)}
        preview.previewView.debugDidDraw={draws.append(DispatchTime.now().uptimeNanoseconds)}
        let frequency=60,steps=frequency*2,started=DispatchTime.now().uptimeNanoseconds
        let period=UInt64(1_000_000_000/frequency)
        source.beginScrollGesture()
        func percentile(_ values:[Double],_ p:Double)->Double {
            guard !values.isEmpty else{return 0}
            let values=values.sorted(),index=Int((Double(values.count-1)*p).rounded())
            return values[index]
        }
        func step(_ index:Int) {
            guard index<steps else {
                let ended=DispatchTime.now().uptimeNanoseconds;source.endScrollGesture()
                preview.previewView.debugScrollPublished=nil;preview.previewView.debugDidDraw=nil
                let publicationTimes=[started]+publications.filter{$0>=started && $0<=ended}+[ended]
                let drawTimes=[started]+draws.filter{$0>=started && $0<=ended}+[ended]
                let publicationGaps=zip(publicationTimes,publicationTimes.dropFirst()).map{Double($1-$0)/1e6}
                let drawGaps=zip(drawTimes,drawTimes.dropFirst()).map{Double($1-$0)/1e6}
                completion(["publicationCount":publicationTimes.count-2,
                    "publicationGapP95Ms":percentile(publicationGaps,0.95),
                    "publicationGapMaxMs":publicationGaps.max() ?? 0,
                    "drawCount":drawTimes.count-2,"drawGapP95Ms":percentile(drawGaps,0.95),
                    "drawGapMaxMs":drawGaps.max() ?? 0])
                return
            }
            source.debugScrollViewport(by:18)
            DispatchQueue.main.asyncAfter(
                deadline:DispatchTime(uptimeNanoseconds:started+UInt64(index+1)*period)){step(index+1)}
        }
        step(0)
    }

    private static func verifyRenderAhead(_ controller:EditorWindowController) {
        let preview=controller.preview,source=controller.source
        func wait(_ remaining:Int,_ ready:@escaping()->Bool,_ completion:@escaping()->Void) {
            guard remaining>0 else{fail("Render-ahead did not settle: \(preview.debugGeometry())")}
            if ready() {completion()}
            else {DispatchQueue.main.asyncAfter(deadline:.now()+0.01){wait(remaining-1,ready,completion)}}
        }
        wait(3000,{controller.hasMeasuredPreviewDocument && !preview.hasPendingPresentation}) {
            var worstLag:CGFloat=0,lagged=0,samples=0
            var lagStarted:UInt64?,longestLag:Double=0
            let started=DispatchTime.now().uptimeNanoseconds
            let initialHits=preview.previewView.debugRenderAheadHits
            let initialPaints=preview.previewView.debugRenderAheadPaints
            source.beginScrollGesture()
            @MainActor func sample() {
                let rect=preview.convert(preview.previewView.bounds,from:preview.previewView)
                check(rect.minY<=1 && rect.maxY>=preview.bounds.height-1,
                    "Render-ahead exposed unpainted viewport: \(rect)")
                let lag=abs(preview.clipOrigin-preview.debugPresentedOrigin)
                worstLag=max(worstLag,lag);samples += 1
                let now=DispatchTime.now().uptimeNanoseconds
                if lag>1 {
                    lagged += 1
                    if lagStarted==nil {lagStarted=now}
                    longestLag=max(longestLag,Double(now-lagStarted!)/1e9)
                } else {lagStarted=nil}
            }
            @MainActor func step(_ index:Int) {
                if index==180 {source.endScrollGesture()}
                guard index<360 else {
                    wait(1500,{!preview.hasPendingPresentation && abs(preview.clipOrigin-preview.debugPresentedOrigin)<1}) {
                        let hits=preview.previewView.debugRenderAheadHits-initialHits
                        let paints=preview.previewView.debugRenderAheadPaints-initialPaints
                        check(hits>180,"Render-ahead did not reuse painted pixels")
                        check(longestLag<0.25 && lagged<samples/5,
                            "Render-ahead lagged excessively: duration=\(longestLag), max=\(worstLag), samples=\(lagged)/\(samples)")
                        print("RENDER AHEAD PASSED: samples=\(samples), lagged=\(lagged), maxLag=\(worstLag), longestLagMS=\(longestLag*1000), cacheHits=\(hits), paints=\(paints), pixelBytes=\(preview.previewView.debugPixelBytes)")
                        fflush(nil);_exit(EXIT_SUCCESS)
                    }
                    return
                }
                let delta:CGFloat=(index%180)<90 ? 120:-120
                if index<180 {source.debugScrollViewport(by:delta)}
                else {preview.debugScrollViewport(by:delta)}
                sample()
                DispatchQueue.main.asyncAfter(deadline:DispatchTime(uptimeNanoseconds:started+UInt64(index+1)*16_666_667)) {
                    sample();step(index+1)
                }
            }
            step(0)
        }
    }

    private static func verifyScrollThroughput(_ controller:EditorWindowController) {
        let preview=controller.preview
        let source=controller.source
        func wait(_ remaining:Int,_ ready:@escaping()->Bool,_ failure:String,_ completion:@escaping()->Void) {
            guard remaining>0 else{fail("\(failure): \(preview.debugGeometry())")}
            if ready() {completion()}
            else {DispatchQueue.main.asyncAfter(deadline:.now()+0.01){wait(remaining-1,ready,failure,completion)}}
        }
        // Exercise steady-state scrolling after complete retained geometry is
        // available while the browser DOM remains bounded.
        wait(900,{controller.hasPreparedDocument && controller.hasMeasuredPreviewDocument &&
            !preview.isRenderingPresentation},
            "Steady-state preview did not become ready") {
            var publications=[UInt64]()
            var draws=[UInt64]()
            var lastPoint:NSPoint?
            preview.previewView.debugScrollPublished={point in
                publications.append(DispatchTime.now().uptimeNanoseconds);lastPoint=point
            }
            preview.previewView.debugDidDraw={draws.append(DispatchTime.now().uptimeNanoseconds)}
            source.reveal(0,alignment:.top)
            wait(300,{abs(preview.visibleWebRange.lowerBound)<0.01 &&
                preview.debugScrollMapError.map{abs($0)<1}==true &&
                !preview.hasPendingPresentation},
                "Preview did not reach the scroll benchmark start") {
                publications.removeAll(keepingCapacity:true)
                draws.removeAll(keepingCapacity:true)
                lastPoint=nil
                let started=DispatchTime.now().uptimeNanoseconds
                let frequency=max(1,CommandLine.arguments.first(where:{$0.hasPrefix("--integration-scroll-hz=")})
                    .flatMap{Int($0.dropFirst("--integration-scroll-hz=".count))} ?? 60)
                let steps=frequency*2
                let period=UInt64(1_000_000_000/frequency)
                source.beginScrollGesture()
                @MainActor func step(_ index:Int) {
                    guard index<steps else {
                        let gestureEnded=DispatchTime.now().uptimeNanoseconds
                        source.endScrollGesture()
                        let expected=preview.visibleWebRange.lowerBound
                        wait(400,{lastPoint.map{abs($0.y-expected)<0.01}==true &&
                            preview.debugScrollMapError.map{abs($0)<1}==true},
                            "Preview did not settle at the latest source viewport " +
                            "(expected=\(expected), published=\(String(describing:lastPoint?.y)), " +
                            "publications=\(publications.count), draws=\(draws.count), " +
                            "mapError=\(String(describing:preview.debugScrollMapError)))") {
                            preview.previewView.debugScrollPublished=nil
                            preview.previewView.debugDidDraw=nil
                            let elapsed=Double(gestureEnded-started)/1e9
                            let active=publications.filter{$0>=started && $0<=gestureEnded}
                            let activeDraws=draws.filter{$0>=started && $0<=gestureEnded}
                            let timeline=[started]+active+[gestureEnded]
                            let gaps=zip(timeline,timeline.dropFirst()).map{Double($1-$0)/1e9}
                            let longestGap=gaps.max() ?? elapsed
                            let rate=Double(active.count)/elapsed
                            let drawTimeline=[started]+activeDraws+[gestureEnded]
                            let drawGaps=zip(drawTimeline,drawTimeline.dropFirst()).map{Double($1-$0)/1e9}
                            let longestDrawGap=drawGaps.max() ?? elapsed
                            let drawRate=Double(activeDraws.count)/elapsed
                            check(active.count>=30,
                                "Preview published only \(active.count) frames during sustained source scrolling (\(rate) fps)")
                            check(activeDraws.count>=30,
                                "Preview drew only \(activeDraws.count) frames during sustained source scrolling (\(drawRate) fps)")
                            check(longestGap<0.1 && longestDrawGap<0.1,
                                "Preview stalled during sustained source scrolling " +
                                "(publication \(longestGap) s, draw \(longestDrawGap) s)")
                            print(String(format:
                                "SCROLL THROUGHPUT PASSED: %d publications (%.1f fps), %d draws (%.1f fps), " +
                                "longest gaps %.1f/%.1f ms",
                                active.count,rate,activeDraws.count,drawRate,longestGap*1000,longestDrawGap*1000))
                            fflush(nil);_exit(EXIT_SUCCESS)
                        }
                        return
                    }
                    source.debugScrollViewport(by:18)
                    DispatchQueue.main.asyncAfter(
                        deadline:DispatchTime(uptimeNanoseconds:started+UInt64(index+1)*period)) {
                        step(index+1)
                    }
                }
                step(0)
            }
        }
    }

    private static func verifySampleDelayedImageStability(_ controller:EditorWindowController,
        document:MarkdownDocument) {
        let preview=controller.preview
        let targetHeading="Section 05 — observing a changing landscape"
        let range=(document.source.string as NSString).range(of:targetHeading)
        check(range.location != NSNotFound,"Sample delayed-image heading is missing")
        func wait(_ remaining:Int,_ ready:@escaping()->Bool,_ failure:String,_ completion:@escaping()->Void) {
            guard remaining>0 else{fail("\(failure): \(preview.debugGeometry())")}
            if ready() {completion()}
            else {DispatchQueue.main.asyncAfter(deadline:.now()+0.01){wait(remaining-1,ready,failure,completion)}}
        }
        controller.source.reveal(range.location,alignment:.top)
        wait(500,{controller.hasPreparedDocument && preview.coversSourceViewport &&
            preview.previewView.debugCount("img[data-astra-delayed-src]")>0},
            "Bounded sample placeholder did not become ready") {
            var publishedScrollPoint:NSPoint?
            preview.previewView.debugScrollSettled={publishedScrollPoint=$0}
            // Re-issue the semantic destination after installing the observer.
            // The first reveal is allowed to settle while the bounded window is
            // being mounted, before this test can observe its final scroll.
            controller.source.reveal(range.location,alignment:.top)
            wait(300,{preview.debugScrollMapError.map{abs($0)<0.01}==true &&
                !preview.hasPendingPresentation &&
                (publishedScrollPoint == nil ||
                    publishedScrollPoint.map{abs($0.y-preview.visibleWebRange.lowerBound)<0.01}==true)},
                "Sample did not settle below its delayed image") {
                preview.previewView.debugScrollSettled=nil
                let visibleHeadings=(4...10).compactMap { index -> (String,CGFloat)? in
                    let value=String(format:"Section %02d — observing a changing landscape",index)
                    guard let y=preview.debugHeadingViewportY(containing:value),
                          y>35,y<preview.bounds.height-35 else{return nil}
                    return (value,y)
                }
                guard let (heading,headingY)=visibleHeadings.first else {
                    fail("Sample delayed-image viewport contains no test heading")
                }
                let region=NSRect(x:20,y:headingY-28,width:max(1,preview.bounds.width-60),height:56)
                let before=capture(preview,rect:region)
                let beforeFrame=preview.committedFrameID
                let beforeOrigin=preview.clipOrigin
                var commits=[PixelCapture]()
                var commitOrigins=[CGFloat](),commitHeadingYs=[CGFloat]()
                preview.debugPresentationCommitted={
                    if preview.committedFrameID>beforeFrame {
                        commits.append(capture(preview,rect:region))
                        commitOrigins.append(preview.clipOrigin)
                        commitHeadingYs.append(preview.debugHeadingViewportY(containing:heading) ?? .nan)
                    }
                }
                wait(800,{preview.committedFrameID>beforeFrame &&
                    preview.previewView.debugCount("img[data-astra-delayed-src]")==0},
                    "Sample delayed image did not finish") {
                    preview.debugPresentationCommitted=nil
                    check(!commits.isEmpty,"Sample delayed image produced no observable commit")
                    for (index,frame) in commits.enumerated() {
                        guard let shift=visualVerticalShift(before,frame,maxShift:80) else {
                            fail("Could not compare sample image frame \(index)")
                        }
                        check(abs(shift)<=1,
                            "Sample delayed image shifted the viewport by \(shift) px in frame \(index); " +
                            "origin \(beforeOrigin) -> \(commitOrigins[index]), heading \(headingY) -> \(commitHeadingYs[index])")
                    }
                    guard let afterY=preview.debugHeadingViewportY(containing:heading) else {
                        fail("Sample heading disappeared after delayed image load")
                    }
                    check(abs(afterY-headingY)<1,
                        "Sample delayed image changed the heading position from \(headingY) to \(afterY)")
                    verifyCoalescedScroll(preview,heading:heading,headingY:afterY) {
                        print("SAMPLE DELAYED IMAGE STABILITY PASSED: \(commits.count) committed frame(s) stayed fixed")
                        fflush(nil);_exit(EXIT_SUCCESS)
                    }
                }
            }
        }
    }

    private static func verifySampleDelayedImageBottom(_ controller:EditorWindowController,
        document:MarkdownDocument,clickBeforeEnd:Bool) {
        let preview=controller.preview
        let marker="End of the example"
        func wait(_ remaining:Int,_ ready:@escaping()->Bool,_ failure:String,_ completion:@escaping()->Void) {
            guard remaining>0 else{fail("\(failure): \(preview.debugGeometry())")}
            if ready() {completion()}
            else {DispatchQueue.main.asyncAfter(deadline:.now()+0.01){wait(remaining-1,ready,failure,completion)}}
        }
        guard let window=controller.window else{fail("Missing integration window")}
        var settled:NSPoint?
        preview.previewView.debugScrollSettled={settled=$0}
        func jumpToEnd(clickFirst:Bool) {
            check(window.makeFirstResponder(controller.source.textView),
                "Could not focus the source editor before Cmd-End")
            if clickFirst {
                check(clickSource(controller.source.textView,at:NSPoint(x:80,y:80)),
                    "Could not synthesize the source click before Cmd-End")
            }
            controller.source.textView.moveToEndOfDocument(nil)
        }
        // The untouched path models a command sent as soon as the document
        // window opens, before a first preview presentation or placeholder is
        // available. Clicking first naturally moves this command later.
        if controller.source.selection.location != document.source.count {
            jumpToEnd(clickFirst:clickBeforeEnd)
        }
        wait(800,{controller.hasPreparedDocument && !preview.displaysCompleteDocument &&
            controller.source.selection.location==document.source.count && preview.coversSourceViewport &&
            preview.debugScrollMapError.map{abs($0)<0.01}==true && !preview.hasPendingPresentation &&
            abs(preview.clipOrigin-preview.debugMaximumOrigin)<0.01 &&
            (settled == nil || settled.map{abs($0.y-preview.visibleWebRange.lowerBound)<0.01}==true)},
            "Cmd-End did not settle at the bounded document boundary") {
            preview.previewView.debugScrollSettled=nil
            check(preview.previewView.debugCount("img[data-astra-delayed-src]")==0,
                "The bounded end window mounted a distant image from the document start")
            guard let beforeY=preview.debugHeadingViewportY(containing:marker) else {
                fail("End marker is not mounted after Cmd-End")
            }
            let region=NSRect(x:20,y:max(0,beforeY-30),width:max(1,preview.bounds.width-60),
                height:min(90,preview.bounds.height-max(0,beforeY-30)))
            let before=capture(preview,rect:region)
            wait(800,{controller.hasMeasuredPreviewDocument && !preview.hasPendingPresentation &&
                abs(preview.clipOrigin-preview.debugMaximumOrigin)<0.01},
                "Background geometry did not finish while pinned at the end") {
                preview.moveViewport()
                guard let afterY=preview.debugHeadingViewportY(containing:marker) else {
                    fail("End marker disappeared after background geometry completion")
                }
                check(abs(afterY-beforeY)<0.01,
                    "Background geometry moved the bottom viewport from \(beforeY) to \(afterY)")
                let after=capture(preview,rect:region)
                guard let backgroundShift=visualVerticalShift(before,after,maxShift:12) else {
                    fail("Could not compare the background-geometry frame")
                }
                check(backgroundShift==0,
                    "Background geometry shifted visible bottom pixels by \(backgroundShift) px")
                    var samplesRemaining=60
                    @MainActor func verifyPostCommitStability() {
                        window.displayIfNeeded()
                        guard let sampledY=preview.debugHeadingViewportY(containing:marker) else {
                            fail("End marker disappeared during post-commit display settlement")
                        }
                        check(abs(sampledY-beforeY)<0.01,
                            "A post-commit callback moved the focused Cmd-End viewport from \(beforeY) to \(sampledY)")
                        let sampled=capture(preview,rect:region)
                        guard let shift=visualVerticalShift(before,sampled,maxShift:12) else {
                            fail("Could not compare a post-commit focused-source frame")
                        }
                        check(shift==0,"A post-commit callback shifted visible pixels by \(shift) px")
                        samplesRemaining -= 1
                        if samplesRemaining>0 {
                            DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {verifyPostCommitStability()}
                        } else {
                            let lockedOrigin=preview.clipOrigin
                            preview.beginScrollGesture()
                            controller.source.debugScrollViewport(by:-40)
                            preview.endScrollGesture()
                            wait(200,{preview.debugScrollMapError.map{abs($0)<0.01}==true &&
                                preview.clipOrigin<lockedOrigin-1},
                                "Explicit source scroll did not release the retained bottom anchor") {
                                let path=clickBeforeEnd ? "clicked source":"untouched startup source"
                                print("BOUNDED BOTTOM PASSED: \(path) Cmd-End stayed exact through background geometry and explicit-scroll release")
                                fflush(stdout);_exit(EXIT_SUCCESS)
                            }
                        }
                    }
                    verifyPostCommitStability()
            }
        }
    }

    private static func verifySourceEndNavigation(_ controller:EditorWindowController,
        document:MarkdownDocument) {
        let source=controller.source
        source.debugSetLayoutCompletionPaused(true)
        func wait(_ remaining:Int,_ ready:@escaping()->Bool,_ failure:String,_ completion:@escaping()->Void) {
            guard remaining>0 else{fail("\(failure): \(source.debugResizeState)")}
            if ready() {completion()}
            else {DispatchQueue.main.asyncAfter(deadline:.now()+0.01){wait(remaining-1,ready,failure,completion)}}
        }
        wait(500,{source.hasMeasuredLayout && source.contentHeight>source.bounds.height*2},
            "Source layout did not become scrollable") {
            let step=max(80,source.bounds.height*0.75)
            source.beginScrollGesture()
            for _ in 0..<24 {source.debugScrollViewport(by:step)}
            for _ in 0..<12 {source.debugScrollViewport(by:-step)}
            source.endScrollGesture()
            guard let window=controller.window else{fail("Missing source integration window")}
            check(window.makeFirstResponder(source.textView),"Could not focus source after scrolling")
            check(clickSource(source.textView,at:NSPoint(x:120,y:source.bounds.midY)),
                "Could not click source after scrolling")
            DispatchQueue.main.async {source.textView.moveToEndOfDocument(nil)}
            DispatchQueue.main.asyncAfter(deadline:.now()+0.05) {
                check(!source.debugHasPendingNavigation,
                    "Cmd-End incorrectly waited for its unmeasured source prefix")
                check(source.selection.location==document.source.count,
                    "Cmd-End did not move immediately to the retained end estimate")
                source.debugSetLayoutCompletionPaused(false)
            }
            wait(500,{source.selection.location==document.source.count && source.debugHasCompleteLayout},
                "Cmd-End did not remain stable while source measurement completed") {
                guard document.source.count>0,
                      let lastY=source.debugRenderedViewportY(for:document.source.count-1) else {
                    fail("Could not locate the final source character")
                }
                check(lastY >= -0.01 && lastY <= source.bounds.height+0.01,
                    "Cmd-End left the final source character outside the viewport at y=\(lastY); retainedLast=\(source.debugMeasuredPosition(for:document.source.count-1)); \(source.debugResizeState)")
                print("SOURCE END NAVIGATION PASSED: scroll down/up, click, and Cmd-End reached visible EOF")
                fflush(nil);_exit(EXIT_SUCCESS)
            }
        }
    }

    private static func verifyCoalescedScroll(_ preview:PreviewPane,heading:String,headingY:CGFloat,
        completion:@escaping()->Void) {
        let distance=min(120,max(40,headingY-70))
        let regionSize=NSSize(width:max(1,preview.bounds.width-60),height:48)
        let before=capture(preview,rect:NSRect(
            x:20,y:headingY-regionSize.height/2,width:regionSize.width,height:regionSize.height))
        var drawn=[CGFloat]()
        var settled:NSPoint?
        // Cached scroll positions are published synchronously for each
        // event. The visible draw must coalesce them to the last position.
        preview.previewView.debugDidDraw={drawn.append(preview.debugPresentedOrigin)}
        preview.previewView.debugScrollSettled={settled=$0}
        for _ in 0..<40 {preview.debugScrollViewport(by:distance/40)}
        let expected=preview.visibleWebRange.lowerBound
        func awaitLatest(_ remaining:Int) {
            guard remaining>0 else {fail("Coalesced scroll did not publish its latest position: \(preview.debugGeometry())")}
            guard !drawn.isEmpty,settled.map({abs($0.y-expected)<0.01}) == true else {
                DispatchQueue.main.asyncAfter(deadline:.now()+0.005){awaitLatest(remaining-1)};return
            }
            preview.previewView.debugDidDraw=nil
            preview.previewView.debugScrollSettled=nil
            check(drawn.allSatisfy{abs($0-preview.clipOrigin)<1},
                "A superseded position was drawn during a coalesced scroll burst: \(drawn)")
            guard let afterY=preview.debugHeadingViewportY(containing:heading) else {
                fail("Coalesced scroll lost its reference heading")
            }
            check(abs((headingY-afterY)-distance)<1,
                "Coalesced scroll moved the DOM by \(headingY-afterY), expected \(distance)")
            let after=capture(preview,rect:NSRect(
                x:20,y:afterY-regionSize.height/2,width:regionSize.width,height:regionSize.height))
            guard let shift=visualVerticalShift(before,after,maxShift:12) else {
                fail("Could not compare coalesced-scroll pixels")
            }
            check(abs(shift)<=1,
                "Coalesced scroll published pixels displaced by \(shift) px from the DOM")
            completion()
        }
        awaitLatest(400)
    }

    private static func verifyAsyncHeightStability(_ controller:EditorWindowController) {
        let preview=controller.preview
        preview.preparedDocument=nil
        preview.scrolling = .independent

        func wait(_ remaining:Int,_ ready:@escaping()->Bool,_ failure:String,_ completion:@escaping()->Void) {
            guard remaining>0 else{fail("\(failure): \(preview.debugGeometry())")}
            if ready() {completion()}
            else {DispatchQueue.main.asyncAfter(deadline:.now()+0.01){wait(remaining-1,ready,failure,completion)}}
        }
        func runScenario(revision:Int,duringGesture:Bool,completion:@escaping()->Void) {
            let scrollSource=HeightTestScrollSource(revision:revision,origin:160)
            preview.scrolling = duringGesture ? .synchronized(scrollSource):.independent
            let initiallyOpen=duringGesture
            let details=RenderedEntry(id:BlockID(UInt64(revision*100)),fragment:.init(kind:"RawHTML",from:0,to:1,
                html:"<details\(initiallyOpen ? " open":"")><summary>Expandable block</summary><div style=\"height:360px\">Expanded body</div></details>",
                id:"details-\(revision)"))
            var entries=[details]
            for index in 0..<40 {
                let marker=index==4 ? "Stable viewport marker \(revision)":"Filler paragraph \(revision)-\(index)"
                entries.append(RenderedEntry(id:BlockID(UInt64(revision*100+index+1)),fragment:.init(kind:"Paragraph",
                    from:index+2,to:index+3,html:"<p>\(marker)</p>",id:"p-\(revision)-\(index)")))
            }
            preview.show(entries,revision:revision,sourceRange:NSRange(location:0,length:entries.count))
            let marker="Stable viewport marker \(revision)"
            wait(500,{preview.lastRevision==revision && preview.debugParagraphViewportY(containing:marker) != nil},
                "Height-change fixture did not publish its collapsed layout") {
                if duringGesture {
                    let startOrigin=preview.clipOrigin,beforeFrame=preview.committedFrameID
                    var committedOrigins=[CGFloat]()
                    preview.debugPresentationCommitted={
                        if preview.displayedDocumentRevision==revision {committedOrigins.append(preview.clipOrigin)}
                    }
                    preview.beginScrollGesture()
                    scrollSource.viewportOrigin=620;preview.moveViewport()
                    check(preview.clipOrigin>startOrigin+100,
                        "Synthetic momentum did not advance the synchronized preview")
                    scrollSource.contentHeight=1980;scrollSource.geometryRevision += 1
                    preview.sourceLayoutChanged()
                    check(preview.debugMapGeometryRevision==scrollSource.geometryRevision,
                        "Source geometry refinement left a stale map active during momentum")
                    check(preview.debugScrollMapError.map{abs($0)<0.01}==true,
                        "Source geometry refinement desynchronized the preview during momentum")
                    preview.previewView.debugToggleFirstDetails()
                    wait(500,{(preview.previewView.debugRect("details")?.height ?? 100)<100},
                        "Element did not shrink during momentum") {
                        check(preview.committedFrameID==beforeFrame,
                            "A height-change frame committed in the middle of a scroll gesture")
                        scrollSource.viewportOrigin=760;preview.moveViewport()
                        let gestureEndOrigin=preview.clipOrigin
                        check(gestureEndOrigin>startOrigin+150,
                            "Momentum stopped before reaching its final source position")
                        preview.endScrollGesture()
                        wait(500,{preview.committedFrameID>beforeFrame &&
                            preview.debugScrollMapError.map{abs($0)<0.01}==true},
                            "Gesture-end height change did not settle at the final source position") {
                            preview.debugPresentationCommitted=nil
                            guard let committedOrigin=committedOrigins.last else {
                                fail("Deferred height change did not commit a frame")
                            }
                            check(abs(committedOrigin-preview.clipOrigin)<0.01,
                                "Gesture end exposed an intermediate jump before final source alignment")
                            check(gestureEndOrigin>startOrigin,
                                "Gesture-end reconciliation reversed the completed momentum")
                            completion()
                        }
                    }
                    return
                }
                guard let documentY=preview.debugParagraphViewportY(containing:marker) else {
                    fail("Missing height-change viewport marker")
                }
                // Force a non-integral logical origin. Ultralight may quantize
                // its painted scroll point, but an element-height correction
                // must preserve this fractional native viewport coordinate.
                var fractionalScrollSettled:NSPoint?
                preview.previewView.debugScrollSettled={fractionalScrollSettled=$0}
                preview.debugScrollViewport(by:max(0,documentY-48)+0.1875)
                let fractionalOrigin=preview.clipOrigin
                wait(300,{fractionalScrollSettled != nil},
                    "Fractional baseline scroll did not settle") {
                    preview.previewView.debugScrollSettled=nil
                    check(abs(preview.clipOrigin-fractionalOrigin)<0.01,
                        "Fractional baseline changed its logical origin while settling")
                    guard let beforeY=preview.debugParagraphViewportY(containing:marker),
                          let beforeDetails=preview.previewView.debugRect("details")?.height else {
                        fail("Could not capture collapsed element geometry")
                    }
                    let pixelRegion=NSRect(x:20,y:beforeY-28,
                        width:max(1,preview.bounds.width-60),height:56)
                    let beforePixels=capture(preview,rect:pixelRegion)
                    let beforeOrigin=preview.clipOrigin,beforeFrame=preview.committedFrameID
                    var committedY=[CGFloat]()
                    preview.debugPresentationCommitted={
                        if preview.displayedDocumentRevision==revision,
                           let y=preview.debugParagraphViewportY(containing:marker) {committedY.append(y)}
                    }
                    preview.previewView.debugToggleFirstDetails()
                    wait(500,{
                        guard let height=preview.previewView.debugRect("details")?.height else{return false}
                        return initiallyOpen ? height<100:height>300
                    },"Element height did not change") {
                        wait(500,{preview.committedFrameID>beforeFrame},
                            "Element height change did not publish a replacement frame") {
                            preview.debugPresentationCommitted=nil
                            guard let afterY=preview.debugParagraphViewportY(containing:marker),
                                  let afterDetails=preview.previewView.debugRect("details")?.height else {
                                fail("Missing expanded element geometry")
                            }
                            let growth=afterDetails-beforeDetails
                            check(abs(growth)>300,"Fixture did not materially change element height")
                            check(abs(afterY-beforeY)<0.01,
                                "Element height change jumped the visible viewport: before=\(beforeY), after=\(afterY)")
                            check(abs((preview.clipOrigin-beforeOrigin)-growth)<0.01,
                                "Viewport compensation did not match element growth")
                            check(committedY.allSatisfy{abs($0-beforeY)<0.01},
                                "An intermediate height-change frame exposed a viewport jump")
                            let afterPixels=capture(preview,rect:pixelRegion)
                            check(beforePixels.bytes==afterPixels.bytes,
                                "Fractionally anchored text changed rasterization despite stable geometry")
                            completion()
                        }
                    }
                }
            }
        }
        func runDelayedImageScenario(completion:@escaping()->Void) {
            let revision=9003
            guard let imageURL=Bundle.main.url(forResource:"ExampleImage",withExtension:"png") else {
                fail("Missing delayed-image fixture")
            }
            let scrollSource=HeightTestScrollSource(revision:revision,origin:420)
            preview.scrolling = .synchronized(scrollSource)
            let image=RenderedEntry(id:BlockID(900300),fragment:.init(kind:"RawHTML",from:0,to:1,
                html:"<img src=\"\(imageURL.absoluteString)\" width=\"640\" alt=\"Delayed image\">",
                id:"delayed-image"))
            var entries=[image]
            for index in 0..<40 {
                let marker=index==10 ? "Delayed image viewport marker":"Delayed filler \(index)"
                entries.append(RenderedEntry(id:BlockID(UInt64(900301+index)),fragment:.init(kind:"Paragraph",
                    from:index+2,to:index+3,html:"<p>\(marker)</p>",id:"delayed-p-\(index)")))
            }
            preview.show(entries,revision:revision,sourceRange:NSRange(location:0,length:entries.count))
            wait(500,{preview.lastRevision==revision &&
                preview.debugParagraphViewportY(containing:"Delayed image viewport marker") != nil},
                "Delayed-image fixture did not publish its placeholder") {
                var published:NSPoint?
                preview.previewView.debugScrollSettled={published=$0}
                preview.beginScrollGesture()
                scrollSource.viewportOrigin -= 40
                preview.moveViewport()
                preview.endScrollGesture()
                wait(300,{published.map{abs($0.y-preview.visibleWebRange.lowerBound)<0.01}==true},
                    "Delayed-image fixture did not publish its baseline scroll") {
                    preview.previewView.debugScrollSettled=nil
                    guard let beforeY=preview.debugParagraphViewportY(containing:"Delayed image viewport marker"),
                          let beforeHeight=preview.previewView.debugRect("img")?.height else {
                        fail("Could not capture delayed-image placeholder geometry")
                    }
                    check(beforeY>40 && beforeY<preview.bounds.height-40,
                        "Delayed-image marker is not inside the test viewport")
                    let pixelRegion=NSRect(x:20,y:beforeY-35,width:max(1,preview.bounds.width-60),height:70)
                    let beforePixels=capture(preview,rect:pixelRegion)
                    let sourceOrigin=scrollSource.viewportOrigin
                    let beforeFrame=preview.committedFrameID
                    var pixelsAtCommit:PixelCapture?
                    preview.debugPresentationCommitted={
                        if preview.displayedDocumentRevision==revision,
                           preview.committedFrameID>beforeFrame,pixelsAtCommit==nil {
                            pixelsAtCommit=capture(preview,rect:pixelRegion)
                        }
                    }
                    wait(900,{
                        preview.committedFrameID>beforeFrame &&
                        (preview.previewView.debugRect("img")?.height ?? 0)>beforeHeight+100
                    },"Delayed image did not load and publish its height change (beforeHeight=\(beforeHeight), " +
                        "beforeFrame=\(beforeFrame))") {
                        preview.debugPresentationCommitted=nil
                        guard let afterY=preview.debugParagraphViewportY(containing:"Delayed image viewport marker") else {
                            fail("Delayed image displaced the viewport marker out of the presentation")
                        }
                        check(scrollSource.viewportOrigin==sourceOrigin,
                            "Delayed image changed the source viewport")
                        check(abs(afterY-beforeY)<1,
                            "Delayed image load jumped the visible preview: before=\(beforeY), after=\(afterY)")
                        guard let pixelsAtCommit else {fail("Delayed image did not expose its atomic commit")}
                        guard let pixelShift=visualVerticalShift(beforePixels,pixelsAtCommit,maxShift:60) else {
                            fail("Could not compare delayed-image commit pixels")
                        }
                        check(abs(pixelShift)<=1,
                            "Delayed image published pixels shifted by \(pixelShift) px at commit")
                        // Exercise the callback that previously discarded the
                        // one-frame anchor and remapped the unchanged source.
                        preview.moveViewport()
                        guard let settledY=preview.debugParagraphViewportY(containing:"Delayed image viewport marker") else {
                            fail("Delayed image lost the marker after source alignment")
                        }
                        check(abs(settledY-beforeY)<1,
                            "Post-load source alignment discarded viewport stability: before=\(beforeY), after=\(settledY)")
                        completion()
                    }
                }
            }
        }
        runScenario(revision:9001,duringGesture:false) {
            runScenario(revision:9002,duringGesture:true) {
                runDelayedImageScenario {
                    print("HEIGHT STABILITY INTEGRATION PASSED: delayed images, idle anchoring, and momentum-end reconciliation remain stable")
                    fflush(nil);_exit(EXIT_SUCCESS)
                }
            }
        }
    }
    private static func verifyParagraphEditStability(_ controller:EditorWindowController,document:MarkdownDocument) {
        let intro="This document is here to explore the editor. Scroll through both panes, resize the window, drag the divider, and edit a paragraph. **Bold**"
        let introRange=(document.source.string as NSString).range(of:intro)
        check(introRange.location != NSNotFound,"Paragraph edit stability fixture is missing its introduction")
        let insertion=NSMaxRange(introRange)+2
        controller.source.reveal(0,alignment:.top)
        @MainActor func waitForStart(_ remaining:Int) {
            guard remaining>0 else{fail("Paragraph edit stability fixture did not settle")}
            guard controller.preview.lastRevision==document.revision,controller.preview.coversSourceViewport,
                  let headingY=controller.preview.debugFirstHeadingViewportY,headingY>=0,headingY<100 else {
                DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForStart(remaining-1)};return
            }
            type("a",at:insertion,referenceY:headingY) { firstY in
                type(" ",at:insertion+1,referenceY:firstY) { _ in
                    print("PARAGRAPH EDIT STABILITY INTEGRATION PASSED: a new paragraph keeps preview alignment before and after trailing space")
                    fflush(nil);_exit(EXIT_SUCCESS)
                }
            }
        }
        @MainActor func type(_ text:String,at location:Int,referenceY:CGFloat,
                             completion:@escaping(CGFloat)->Void) {
            controller.source.textView.setSelectedRange(NSRange(location:location,length:0))
            controller.source.textView.insertText(text,replacementRange:NSRange(location:location,length:0))
            let revision=document.revision
            @MainActor func awaitEdit(_ remaining:Int) {
                guard remaining>0 else{fail("Paragraph edit stability revision \(revision) did not settle")}
                if let transientY=controller.preview.debugFirstHeadingViewportY {
                    check(abs(transientY-referenceY)<4,
                        "Preview shifted while inserting \(text.debugDescription): before=\(referenceY), after=\(transientY), \(controller.preview.debugGeometry())")
                }
                if controller.preview.lastRevision==revision,let headingY=controller.preview.debugFirstHeadingViewportY {
                    check(abs(headingY-referenceY)<4,
                        "Preview remained shifted after inserting \(text.debugDescription): before=\(referenceY), after=\(headingY), \(controller.preview.debugGeometry())")
                    completion(headingY);return
                }
                DispatchQueue.main.asyncAfter(deadline:.now()+0.002){awaitEdit(remaining-1)}
            }
            awaitEdit(2000)
        }
        waitForStart(1000)
    }
    private static func verifyCommentEditStability(_ controller:EditorWindowController,document:MarkdownDocument) {
        let suffix=(1...35).map{"Paragraph \($0) after the comments keeps this fixture tall enough to scroll."}
            .joined(separator:"\n\n")
        let firstText="First commented paragraph is deliberately long enough to wrap across several source and preview lines while remaining anchored at the top."
        let secondText="Second commented paragraph is also long enough to wrap, matching the editing case where a new paragraph is typed between two comments."
        let base="# Comment edit stability\n\n\(firstText)\n\nMiddle paragraph.\n\n\(secondText)\n\n\(suffix)"
        let first=(base as NSString).range(of:firstText)
        let second=(base as NSString).range(of:secondText)
        let author="Integration Test",created="2026-10-13T19:00:00Z"
        let firstComment=MarkdownComments.comment(in:base,selection:first,body:"First",author:author,created:created)
        let secondComment=MarkdownComments.comment(in:base,selection:second,body:"Second",author:author,created:created)
        var fixture=base
        for (comment,location) in [(secondComment,NSMaxRange(second)),(firstComment,NSMaxRange(first))] {
            let insertion=MarkdownComments.insertion(for:comment,in:fixture,at:location)
            fixture=(fixture as NSString).replacingCharacters(in:NSRange(location:location,length:0),with:insertion)
        }
        document.replace(NSRange(location:0,length:document.source.count),with:fixture)
        func commentRects()->[NSRect]? {
            let commentSelectors=controller.debugComments.flatMap {value in
                let id=value.comment.id
                return [".markato-comment-highlight[data-comment-id=\"\(id)\"]",
                        ".markato-comment-bubble[data-comment-id=\"\(id)\"]"]
            }
            let values=commentSelectors.compactMap {controller.preview.previewView.debugRect($0)}
            return values.count==commentSelectors.count ? values:nil
        }
        @MainActor func verifyCursorMovement() {
            guard let window=controller.window,
                  let right=arrowKeyEvent(124,character:unichar(NSRightArrowFunctionKey),window:window),
                  let down=arrowKeyEvent(125,character:unichar(NSDownArrowFunctionKey),window:window) else {
                fail("Could not create cursor-movement regression events")
            }
            let sourceOrigin=controller.source.viewportOrigin
            let previewOrigin=controller.preview.clipOrigin
            controller.source.textView.keyDown(with:right)
            DispatchQueue.main.asyncAfter(deadline:.now()+0.03) {
                check(abs(controller.source.viewportOrigin-sourceOrigin)<0.5,
                    "An in-viewport cursor move unexpectedly scrolled the source")
                check(abs(controller.preview.clipOrigin-previewOrigin)<1,
                    "An in-viewport cursor move changed the preview viewport")
                let bottom=controller.source.debugRenderedOffset(
                    atViewportY:max(1,controller.source.bounds.height-2))
                controller.source.textView.setSelectedRange(NSRange(location:bottom,length:0))
                let beforeSourceScroll=controller.source.viewportOrigin
                let beforePreviewScroll=controller.preview.clipOrigin
                @MainActor func moveBeyondViewport(_ remaining:Int) {
                    guard remaining>0 else{fail("Cursor movement did not scroll beyond the source viewport")}
                    controller.source.textView.keyDown(with:down)
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                        if abs(controller.source.viewportOrigin-beforeSourceScroll)>0.5 {
                            @MainActor func waitForSync(_ syncRemaining:Int) {
                                guard syncRemaining>0 else {
                                    fail("Cursor-induced source scrolling did not resume preview synchronization")
                                }
                                if abs(controller.preview.clipOrigin-beforePreviewScroll)>1,
                                   controller.preview.debugScrollMapError.map({abs($0)<0.01})==true {
                                    verifyScrollSupersedesEdit();return
                                }
                                DispatchQueue.main.asyncAfter(deadline:.now()+0.005) {
                                    waitForSync(syncRemaining-1)
                                }
                            }
                            waitForSync(500)
                        } else {moveBeyondViewport(remaining-1)}
                    }
                }
                moveBeyondViewport(20)
            }
        }
        @MainActor func verifyScrollSupersedesEdit() {
            let text=document.source.string as NSString
            let edited=text.range(of:"Middle paragraph.typing")
            guard edited.location != NSNotFound else{fail("Could not find the edited paragraph before scroll supersession")}
            let insertion=NSMaxRange(edited)
            controller.source.textView.setSelectedRange(NSRange(location:insertion,length:0))
            controller.source.textView.insertText("!",replacementRange:NSRange(location:insertion,length:0))
            let revision=document.revision
            let sourceBefore=controller.source.viewportOrigin
            let previewBefore=controller.preview.clipOrigin
            // Scroll before the edited revision can commit. This newer source
            // navigation must cancel the edit destination for the late frame.
            controller.source.beginScrollGesture()
            controller.source.debugPrepareForUserScroll()
            controller.source.debugScrollViewport(by:160)
            controller.source.endScrollGesture()
            @MainActor func waitForScroll(_ remaining:Int) {
                guard remaining>0 else {
                    fail("A late edit presentation pulled the preview away from source scrolling: " +
                        "source=\(controller.source.viewportOrigin), mapError=\(String(describing:controller.preview.debugScrollMapError)), " +
                        controller.preview.debugGeometry())
                }
                if controller.preview.lastRevision==revision,
                   controller.preview.debugScrollMapError.map({abs($0)<0.01})==true {
                    check(controller.source.viewportOrigin>sourceBefore+100,
                        "The source did not perform the regression scroll")
                    check(abs(controller.preview.clipOrigin-previewBefore)>20,
                        "The preview did not follow the regression scroll")
                    guard let editedY=controller.preview.debugParagraphViewportY(containing:"Middle paragraph") else {
                        fail("Edited paragraph disappeared after scroll superseded the edit")
                    }
                    check(abs(editedY-controller.source.readingAnchorViewportY)>40,
                        "The late edit frame pulled the paragraph back to the reading anchor")
                    print("COMMENT EDIT STABILITY INTEGRATION PASSED: invisible edits reveal once, visible edits and cursor moves stay put, passive publication cannot snap back, and cursor/source scrolling resumes synchronization")
                    fflush(nil);_exit(EXIT_SUCCESS)
                }
                DispatchQueue.main.asyncAfter(deadline:.now()+0.005){waitForScroll(remaining-1)}
            }
            waitForScroll(1000)
        }
        @MainActor func type(_ characters:[Character],at location:Int,index:Int) {
            guard index<characters.count else {
                verifyCursorMovement();return
            }
            let insertion=String(characters[index])
            let originBeforeEdit=controller.preview.clipOrigin
            controller.source.textView.setSelectedRange(NSRange(location:location,length:0))
            controller.source.textView.insertText(insertion,replacementRange:NSRange(location:location,length:0))
            let revision=document.revision
            @MainActor func awaitCharacter(_ remaining:Int) {
                guard remaining>0 else{fail("Comment edit stability character \(index+1) did not settle")}
                if controller.preview.lastRevision==revision,
                   let editedY=controller.preview.debugParagraphViewportY(containing:"Middle paragraph") {
                    check(abs(editedY-controller.source.editAnchorViewportY)<32,
                        "Edit character \(index+1) did not keep the preview synchronized to the edit site " +
                        "(paragraph=\(editedY), sourceEditY=\(controller.source.editAnchorViewportY), " +
                        "\(controller.preview.debugGeometry()))")
                    if index==0 {
                        check(abs(controller.preview.clipOrigin-originBeforeEdit)>20,
                            "An invisible edit did not reveal its preview position")
                    } else {
                        check(abs(controller.preview.clipOrigin-originBeforeEdit)<1,
                            "A visible edit unnecessarily moved the preview viewport " +
                            "(before=\(originBeforeEdit), after=\(controller.preview.clipOrigin))")
                    }
                    guard commentRects() != nil else{fail("Comment geometry disappeared after character \(index+1)")}
                    let settledOrigin=controller.preview.clipOrigin
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.05) {
                        guard let delayedY=controller.preview.debugParagraphViewportY(containing:"Middle paragraph") else {
                            fail("Edited paragraph disappeared after character \(index+1) settled")
                        }
                        check(abs(controller.preview.clipOrigin-settledOrigin)<1 && abs(delayedY-editedY)<1,
                            "Passive publication or source relayout corrected the one-shot edit jump " +
                            "after character \(index+1) (origin \(settledOrigin) -> \(controller.preview.clipOrigin), " +
                            "paragraph \(editedY) -> \(delayedY), \(controller.preview.debugGeometry()))")
                        type(characters,at:location+insertion.utf16.count,index:index+1)
                    }
                    return
                }
                DispatchQueue.main.asyncAfter(deadline:.now()+0.005){awaitCharacter(remaining-1)}
            }
            awaitCharacter(1000)
        }
        @MainActor func waitForSetup(_ remaining:Int) {
            guard remaining>0 else{fail("Comment edit stability fixture did not settle: \(controller.preview.debugGeometry())")}
            if controller.debugComments.count==2,controller.preview.lastRevision==document.revision,
               controller.preview.previewView.debugText.contains("Second commented paragraph") {
                let middle=(document.source.string as NSString).range(of:"Middle paragraph.")
                controller.source.reveal(0,alignment:.top)
                @MainActor func waitForPosition(_ positionRemaining:Int) {
                    guard positionRemaining>0 else{fail("Could not position the comment edit stability fixture")}
                    guard let y=controller.preview.debugParagraphViewportY(containing:"First commented paragraph"),
                          let firstRect=controller.preview.previewView.debugRect("p",containing:"First commented paragraph"),
                          let middleRect=controller.preview.previewView.debugRect("p",containing:"Middle paragraph"),
                          let secondRect=controller.preview.previewView.debugRect("p",containing:"Second commented paragraph"),
                          commentRects() != nil,y>=0,y<300,controller.preview.coversSourceViewport else {
                        DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForPosition(positionRemaining-1)};return
                    }
                    let commentedGap=middleRect.minY-firstRect.maxY
                    let plainGap=secondRect.minY-middleRect.maxY
                    check(abs(commentedGap-plainGap)<0.5,
                        "A commented paragraph changed paragraph spacing: commented=\(commentedGap), plain=\(plainGap)")
                    controller.preview.debugScrollViewport(by:max(400,controller.preview.bounds.height*0.7))
                    guard let hiddenMiddle=controller.preview.debugParagraphViewportY(containing:"Middle paragraph"),
                          hiddenMiddle<0 else {
                        fail("Could not move the edit target outside the preview before the visibility regression")
                    }
                    type(Array("typing"),at:NSMaxRange(middle),index:0)
                }
                waitForPosition(500);return
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForSetup(remaining-1)}
        }
        waitForSetup(1000)
    }
    private static func verifyCommentSourceFoldEditing(_ controller:EditorWindowController,
                                                        document:MarkdownDocument) {
        // This check exercises editing and measuring the serialized body. Do
        // not inherit the user's preference, which normally folds that body.
        controller.source.showsCommentSource=true
        let prefix=(1...20).map{"Leading paragraph \($0) keeps the comment away from the document boundary."}
            .joined(separator:"\n\n")
        let base="# Comment source fold\n\n\(prefix)\n\nThe anchor word is precise.\n\nDownstream sentinel stays put.\n\n"
            + (1...30).map{"Trailing paragraph \($0) keeps the source document scrollable."}.joined(separator:"\n\n")
        let anchor=(base as NSString).range(of:"anchor")
        let comment=MarkdownComments.comment(in:base,selection:anchor,body:"Short note.",author:"")
        let blockEnd=(base as NSString).range(of:"The anchor word is precise.\n").upperBound
        let fixture=(base as NSString).replacingCharacters(in:NSRange(location:blockEnd,length:0),
            with:MarkdownComments.insertion(for:comment,in:base,at:blockEnd))
        document.replace(NSRange(location:0,length:document.source.count),with:fixture)
        let longBody=Array(repeating:"A long edited comment body must remain readable in the source panel.",count:24)
            .joined(separator:" ")+"\n\n- first detail\n- second detail"

        func checkReadableBody(first:String,last:String,message:String) {
            let source=document.source.string as NSString
            let firstRange=source.range(of:first),lastRange=source.range(of:last,options:.backwards)
            check(firstRange.location != NSNotFound && lastRange.location != NSNotFound,
                "\(message): body text is missing")
            guard let firstY=controller.source.debugRenderedViewportY(for:firstRange.location),
                  let lastY=controller.source.debugRenderedViewportY(for:lastRange.location) else {
                fail("\(message): body text has no source geometry")
            }
            check(lastY>firstY+10,
                "\(message): the body is still collapsed (first=\(firstY), last=\(lastY))")
            check((controller.source.debugCommentMinimumLineHeight ?? 0)>10,
                "\(message): wrapped comment rows do not have a readable line height")
        }

        func checkSentinelPosition(_ referenceY:CGFloat,_ message:String) {
            let source=document.source.string as NSString
            let sentinel=source.range(of:"Downstream sentinel")
            guard sentinel.location != NSNotFound,
                  let y=controller.source.debugRenderedViewportY(for:sentinel.location) else {
                fail("\(message): downstream sentinel has no source geometry")
            }
            let relayout=controller.source.debugLastEditRelayout ?? "none"
            check(abs(y-referenceY)<1,
                "\(message): source viewport flickered (sentinel=\(sentinel.location), before=\(referenceY), after=\(y), relayout=\(relayout))")
        }

        @MainActor func editSerializedBody() {
            let source=document.source.string as NSString
            let tiny=source.range(of:"Tiny.")
            guard tiny.location != NSNotFound else{fail("Could not find the serialized comment body")}
            let addition=" "+Array(repeating:"direct source edit",count:40).joined(separator:" ")+" final direct words"
            let insertion=NSMaxRange(tiny)
            controller.source.debugAlignViewport(at:insertion,
                viewportY:controller.source.readingAnchorViewportY)
            controller.source.textView.setSelectedRange(NSRange(location:insertion,length:0))
            insertAfterCommentCommand(addition,range:NSRange(location:insertion,length:0),in:controller,document:document)
            let editDestinationY=controller.source.editAnchorViewportY
            let revision=document.revision
            @MainActor func waitForDirectEdit(_ remaining:Int) {
                guard remaining>0 else{fail("Direct serialized-comment edit did not settle")}
                let current=document.source.string as NSString
                let sentinel=current.range(of:"Downstream sentinel")
                if controller.preview.lastRevision==revision,
                   controller.source.textView.string==document.source.string,
                   controller.debugComments.first?.comment.body.hasSuffix("final direct words")==true,
                   sentinel.location != NSNotFound {
                    checkReadableBody(first:"Tiny.",last:"final direct words",
                        message:"Direct source comment edit")
                    guard let anchorY=controller.preview.debugParagraphViewportY(
                        containing:"The anchor word is precise") else {
                        fail("Direct serialized-comment edit lost its resolved Markdown anchor")
                    }
                    check(abs(anchorY-editDestinationY)<32,
                        "Direct serialized-comment edit did not perform its one-shot navigation " +
                        "(anchorY=\(anchorY), editDestinationY=\(editDestinationY), " +
                        "settledReadingY=\(controller.source.readingAnchorViewportY), " +
                        "\(controller.preview.debugGeometry()))")
                    let sourceOrigin=controller.source.viewportOrigin
                    let previewOrigin=controller.preview.clipOrigin
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.15) {
                    guard let delayedAnchorY=controller.preview.debugParagraphViewportY(
                        containing:"The anchor word is precise") else {
                        fail("Direct serialized-comment edit lost its anchor after publication settled")
                    }
                    check(abs(controller.preview.clipOrigin-previewOrigin)<1 && abs(delayedAnchorY-anchorY)<1,
                        "Passive publication corrected the direct serialized-comment edit jump " +
                        "(origin \(previewOrigin) -> \(controller.preview.clipOrigin), " +
                        "anchor \(anchorY) -> \(delayedAnchorY), \(controller.preview.debugGeometry()))")
                    // Model the AppKit ordering behind the regression: a
                    // comment reflow leaves the live-scroll lifecycle marked
                    // active while the committed preview still has a
                    // post-edit viewport lock. Explicit source input must
                    // capture the preview even when beginScrollGesture is a
                    // no-op because that lifecycle flag is already active.
                    controller.source.beginScrollGesture()
                    controller.preview.debugHoldViewportAtCurrentOrigin()
                    controller.source.debugPrepareForUserScroll()
                    controller.source.debugScrollViewport(by:80)
                    controller.source.endScrollGesture()
                    @MainActor func waitForScrollSync(_ scrollRemaining:Int) {
                        guard scrollRemaining>0 else {
                            fail("Source scrolling stopped driving the preview after a direct serialized-comment edit " +
                                "(sourceBefore=\(sourceOrigin), sourceAfter=\(controller.source.viewportOrigin), " +
                                "previewBefore=\(previewOrigin), previewAfter=\(controller.preview.clipOrigin), " +
                                "detached=\(controller.preview.debugIsIndependentlyScrolled), " +
                                "mapError=\(String(describing:controller.preview.debugScrollMapError)))")
                        }
                        if abs(controller.source.viewportOrigin-sourceOrigin)>40,
                           !controller.preview.debugIsIndependentlyScrolled,
                           abs(controller.preview.clipOrigin-previewOrigin)>1,
                           controller.preview.debugScrollMapError.map({abs($0)<0.01})==true {
                            print("COMMENT SOURCE READABILITY INTEGRATION PASSED: comment edits center their Markdown anchor, remain fixed through publication, keep the complete body visible, and resume synchronization on source scroll")
                            fflush(nil);_exit(EXIT_SUCCESS)
                        }
                        DispatchQueue.main.asyncAfter(deadline:.now()+0.005) {
                            waitForScrollSync(scrollRemaining-1)
                        }
                    }
                    waitForScrollSync(1000)
                    }
                    return
                }
                DispatchQueue.main.asyncAfter(deadline:.now()+0.005){waitForDirectEdit(remaining-1)}
            }
            waitForDirectEdit(1000)
        }

        @MainActor func saveBody(_ body:String,phase:Int) {
            guard let id=controller.debugComments.first?.comment.id else{fail("Missing comment before fold edit")}
            controller.debugOpenCommentPopover(id)
            check(controller.debugCommentPopoverIsShown,"Could not open the existing comment editor")
            let sourceBefore=document.source.string as NSString
            let sentinelBefore=sourceBefore.range(of:"Downstream sentinel")
            guard sentinelBefore.location != NSNotFound,
                  let referenceY=controller.source.debugRenderedViewportY(for:sentinelBefore.location) else {
                fail("Could not capture the source position before comment edit \(phase)")
            }
            controller.debugSetCommentPopoverText(body)
            checkSentinelPosition(referenceY,"Typing in popover before comment edit \(phase)")
            check(controller.debugPressCommentReturn(shift:false),"Could not save the edited comment body")
            checkSentinelPosition(referenceY,"Immediate popover comment edit \(phase)")
            let revision=document.revision
            @MainActor func waitForSave(_ remaining:Int) {
                guard remaining>0 else{fail("Folded comment edit \(phase) did not settle")}
                checkSentinelPosition(referenceY,"Popover comment edit \(phase)")
                let text=document.source.string as NSString
                let sentinel=text.range(of:"Downstream sentinel")
                if controller.preview.lastRevision==revision,
                   controller.debugComments.first?.comment.body==body,
                   controller.source.textView.string==document.source.string,
                   sentinel.location != NSNotFound {
                    if phase==1 {
                        checkReadableBody(first:"A long edited comment body",last:"second detail",
                            message:"Popover comment edit")
                        saveBody("Tiny.",phase:2);return
                    }
                    editSerializedBody();return
                }
                DispatchQueue.main.asyncAfter(deadline:.now()+0.005){waitForSave(remaining-1)}
            }
            waitForSave(1000)
        }
        @MainActor func waitForSetup(_ remaining:Int) {
            guard remaining>0 else{fail("Comment source-fold fixture did not settle")}
            let text=document.source.string as NSString
            let sentinel=text.range(of:"Downstream sentinel")
            if controller.debugComments.count==1,
               controller.debugComments.first?.comment.body=="Short note.",
               controller.preview.lastRevision==document.revision,
               controller.source.debugHasCompleteLayout,
               sentinel.location != NSNotFound {
                controller.source.reveal(sentinel.location,alignment:.top)
                @MainActor func waitForPosition(_ positionRemaining:Int) {
                    guard positionRemaining>0 else{fail("Could not position the comment source-readability fixture")}
                    guard let referenceY=controller.source.debugRenderedViewportY(for:sentinel.location),
                          abs(referenceY)<5 else {
                        DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForPosition(positionRemaining-1)}
                        return
                    }
                    saveBody(longBody,phase:1)
                }
                waitForPosition(500)
                return
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForSetup(remaining-1)}
        }
        waitForSetup(1000)
    }
    private static func verifyCommentCompactMigration(_ controller:EditorWindowController,
                                                       document:MarkdownDocument) {
        let selected="""
        First identifying words begin a long comment anchor that spans this paragraph.

        The noisy middle should not be repeated in the persisted comment record.

        Last identifying words finish the long comment anchor.
        """
        let encoder=JSONEncoder();encoder.outputFormatting=[.withoutEscapingSlashes]
        let quoted=String(decoding:try! encoder.encode(selected),as:UTF8.self)
        let verbose="<!-- Keep the comment visible. | \(quoted) | markato-comment:v3 -->"
        let fixture=selected+"\n\n"+verbose+"\n\nFollowing paragraph.\n"
        document.replace(NSRange(location:0,length:document.source.count),with:fixture)
        @MainActor func insertMaximumCollision(_ value:ResolvedMarkdownComment) {
            guard let anchor=value.anchorRange else{fail("Migrated comment lost its anchor")}
            let collision="\n\(selected.prefix(96)) competing text \(selected.suffix(96))\n"
            controller.source.textView.setSelectedRange(NSRange(location:NSMaxRange(anchor),length:0))
            controller.source.textView.insertText(collision,
                replacementRange:NSRange(location:NSMaxRange(anchor),length:0))
            @MainActor func waitForExactFallback(_ remaining:Int) {
                guard remaining>0 else{fail("Endpoint collision did not produce an exact selector")}
                if let current=controller.debugComments.first,
                   controller.preview.lastRevision==document.revision,
                   current.comment.anchor.startExact==nil,
                   current.comment.anchor.endExact==nil {
                    let record=(document.source.string as NSString).substring(with:current.recordRange)
                    check(!record.contains(" ... "),
                        "A non-unique endpoint pair remained compact")
                    check(record.contains("noisy middle"),
                        "Exact-selector fallback did not persist the complete anchor")
                    check(current.anchorRange==anchor,
                        "Endpoint collision moved the live comment anchor")
                    print("COMMENT COMPACT MIGRATION INTEGRATION PASSED: migration, endpoint lengthening, and exact fallback stay attached")
                    fflush(nil);_exit(EXIT_SUCCESS)
                }
                DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForExactFallback(remaining-1)}
            }
            waitForExactFallback(1000)
        }
        @MainActor func insertShortCollision(_ value:ResolvedMarkdownComment) {
            guard let anchor=value.anchorRange,
                  let oldStart=value.comment.anchor.startExact,
                  let oldEnd=value.comment.anchor.endExact else {
                fail("Migrated comment did not expose compact endpoints")
            }
            let collision="\n\(oldStart) competing text \(oldEnd)\n"
            controller.source.textView.setSelectedRange(NSRange(location:NSMaxRange(anchor),length:0))
            controller.source.textView.insertText(collision,
                replacementRange:NSRange(location:NSMaxRange(anchor),length:0))
            @MainActor func waitForLengthening(_ remaining:Int) {
                guard remaining>0 else{fail("Short endpoint collision was not repaired")}
                if let current=controller.debugComments.first,
                   controller.preview.lastRevision==document.revision,
                   let newStart=current.comment.anchor.startExact,
                   let newEnd=current.comment.anchor.endExact,
                   newStart != oldStart,newEnd != oldEnd {
                    let record=(document.source.string as NSString).substring(with:current.recordRange)
                    check(record.contains(" ... "),
                        "A repairable short collision unnecessarily expanded the selector")
                    check(newStart.count>oldStart.count && newEnd.count>oldEnd.count,
                        "Short collision did not lengthen both endpoints")
                    check(current.anchorRange==anchor,
                        "Lengthening endpoints moved the live comment anchor")
                    insertMaximumCollision(current);return
                }
                DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForLengthening(remaining-1)}
            }
            waitForLengthening(1000)
        }
        @MainActor func waitForMigration(_ remaining:Int) {
            guard remaining>0 else{fail("Verbose comment selector was not migrated")}
            if let value=controller.debugComments.first,
               controller.preview.lastRevision==document.revision,
               value.comment.body=="Keep the comment visible." {
                let text=document.source.string as NSString
                let record=text.substring(with:value.recordRange)
                if record.contains(" ... ") {
                    check(record.contains("noisy middle")==false,
                        "Compact comment record retained its verbose middle")
                    check((record as NSString).range(of:" | ").location<120,
                        "Migrated selector still hides the comment body")
                    check(value.anchorRange==(fixture as NSString).range(of:selected),
                        "Compact migration changed the resolved multi-paragraph anchor")
                    insertShortCollision(value);return
                }
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForMigration(remaining-1)}
        }
        waitForMigration(1000)
    }
    private static func verifyPreviewSelection(_ web:HTMLPreviewView,paragraph:String) {
        guard let window=web.window,let rect=web.debugRect("p",containing:paragraph) else {
            fail("Missing selection fixture")
        }
        func send(_ type:NSEvent.EventType,_ offset:CGFloat) {
            let point=web.convert(NSPoint(x:rect.minX+offset,y:rect.midY),to:nil)
            guard let event=NSEvent.mouseEvent(with:type,location:point,modifierFlags:[],
                timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,
                context:nil,eventNumber:1,clickCount:1,pressure:1) else{fail("Missing selection event")}
            switch type {
            case .leftMouseDown:web.mouseDown(with:event)
            case .leftMouseDragged:web.mouseDragged(with:event)
            case .leftMouseUp:web.mouseUp(with:event)
            default:fail("Unexpected selection event")
            }
        }
        send(.leftMouseDown,1)
        for offset in 2...120 {send(.leftMouseDragged,CGFloat(offset))}
        send(.leftMouseUp,120)
        guard let copy=NSApp.mainMenu?.item(withTitle:"Edit")?.submenu?.item(withTitle:"Copy") else {
            fail("Missing Edit → Copy")
        }
        // The offscreen test window can have a first responder without being the app's key window.
        check(copy.keyEquivalent=="c" && copy.keyEquivalentModifierMask == .command &&
            copy.action == #selector(NSText.copy(_:)) && copy.target == nil &&
            window.firstResponder === web && web.responds(to:copy.action),
            "Preview selection must receive the standard Copy action")
        let selected=web.debugSelectedText
        check(selected==paragraph,"Preview selection ended at \(selected.debugDescription)")
    }

    private static func verifyEmptyDocumentEdits(_ controller:EditorWindowController,document:MarkdownDocument) {
        let preview=controller.preview
        func wait(_ remaining:Int,_ ready:@escaping()->Bool,_ failure:String,_ completion:@escaping()->Void) {
            guard remaining>0 else{fail("\(failure): \(preview.debugGeometry())")}
            if ready() {completion()}
            else {DispatchQueue.main.asyncAfter(deadline:.now()+0.01){wait(remaining-1,ready,failure,completion)}}
        }
        func waitForText(_ text:String,_ completion:@escaping()->Void) {
            wait(500,{preview.lastRevision==document.revision && !preview.isShowingLoadingState &&
                preview.previewView.debugText.contains(text)},"Single-block preview did not settle",completion)
        }
        func verifyPanelSelections(_ paragraph:String,_ completion:@escaping()->Void) {
            let web=preview.previewView,source=controller.source.textView
            let range=NSRange(location:document.source.count-paragraph.utf16.count,length:3)
            source.setSelectedRange(range)
            verifyPreviewSelection(web,paragraph:paragraph)
            wait(500,{source.selectedRange().length==0},"Preview did not clear source selection") {
                check(web.debugSelectedText==paragraph,"Preview lost its selection")
                source.window?.makeFirstResponder(source)
                source.setSelectedRange(NSRange(location:range.location,length:0),affinity:.downstream,stillSelecting:true)
                check(web.debugSelectedText==paragraph,"A source caret cleared the preview selection")
                source.setSelectedRange(range,affinity:.downstream,stillSelecting:true)
                check(web.debugSelectedText.isEmpty,"Source drag did not clear preview before mouse-up")
                source.setSelectedRange(range,affinity:.downstream,stillSelecting:false)
                // Switch back before the renderer's queued selection callbacks run.
                verifyPreviewSelection(web,paragraph:paragraph)
                source.window?.makeFirstResponder(source)
                source.setSelectedRange(NSRange(location:range.location,length:2))
                DispatchQueue.main.async {
                    check(source.selectedRange().length==2 && web.debugSelectedText.isEmpty,
                        "Delayed preview selection displaced the newer source selection")
                    completion()
                }
            }
        }
        wait(500,{preview.lastRevision==document.revision && !preview.isShowingLoadingState &&
            preview.preparedFragmentCount==0},"Fresh empty preview did not settle") {
            document.replace(NSRange(location:0,length:0),with:"# Heading")
            waitForText("Heading") {
                check(preview.preparedFragmentCount==1,"A heading-only document must mount one fragment")
                document.replace(NSRange(location:0,length:document.source.count),with:"Plain text")
                waitForText("Plain text") {
                    check(preview.preparedFragmentCount==1,"A paragraph-only document must mount one fragment")
                    let fixture="# Section\n\nBody\n\n## Subsection\n\nMore text\n\n### Tail\n\nExisting paragraph"
                    document.replace(NSRange(location:0,length:document.source.count),with:fixture)
                    waitForText("Existing paragraph") {
                        @MainActor func typeNewParagraph(_ characters:[Character],_ index:Int=0) {
                            guard index<characters.count else {
                                verifyPanelSelections(String(characters)) {
                                    document.replace(NSRange(location:0,length:document.source.count),with:"")
                                    wait(500,{preview.lastRevision==document.revision && !preview.isShowingLoadingState &&
                                        preview.preparedFragmentCount==0 && preview.previewView.debugText.isEmpty},
                                        "Deleting all source did not clear the preview") {
                                        print("EMPTY EDITS INTEGRATION PASSED: empty startup, single blocks, character-by-character new paragraph, and delete-all")
                                        fflush(nil);_exit(EXIT_SUCCESS)
                                    }
                                }
                                return
                            }
                            let prefix=index==0 ? "\n\n":""
                            let insertion="\(prefix)\(characters[index])"
                            controller.source.textView.setSelectedRange(NSRange(location:document.source.count,length:0))
                            controller.source.textView.insertText(insertion,
                                replacementRange:controller.source.textView.selectedRange())
                            // The source retains a trailing space even when
                            // the rendered paragraph is byte-for-byte identical.
                            let expected=String(characters[0...index]).trimmingCharacters(in:.whitespaces)
                            let retained=String(characters[..<index]).trimmingCharacters(in:.whitespaces)
                            @MainActor func awaitCharacter(_ remaining:Int) {
                                guard remaining>0 else {
                                    fail("New paragraph character \(index+1) did not commit: \(preview.debugGeometry())")
                                }
                                let text=preview.debugCommittedHTML
                                check(!preview.isShowingLoadingState,
                                    "Typing character \(index+1) flashed the loading preview")
                                if !retained.isEmpty {
                                    check(text.contains(retained),
                                        "New paragraph disappeared while character \(index+1) rendered: retained \(retained.debugDescription), got \(text.debugDescription)")
                                }
                                if preview.lastRevision==document.revision {
                                    let forced=preview.previewView.debugLastForcedPaintRevision==document.revision
                                    check(forced == (characters[index] != " "),
                                        "Unexpected forced paint for \(expected.debugDescription) at index \(index)")
                                    check(text.contains(expected),
                                        "New paragraph disappeared after character \(index+1): expected \(expected.debugDescription), got \(text.debugDescription)")
                                    guard let rect=preview.previewView.debugRect("p",containing:expected) else {
                                        fail("New paragraph has no geometry after character \(index+1)")
                                    }
                                    let pixels=capture(preview.previewView,rect:rect)
                                    check(pixels.inkRows.reduce(0,+)>2,
                                        "New paragraph has geometry but no painted pixels after character \(index+1)")
                                    typeNewParagraph(characters,index+1)
                                } else {
                                    DispatchQueue.main.asyncAfter(deadline:.now()+0.001){awaitCharacter(remaining-1)}
                                }
                            }
                            awaitCharacter(5000)
                        }
                        typeNewParagraph(Array("zyx next"))
                    }
                }
            }
        }
    }
    private static func verifyOutline(_ controller:EditorWindowController,document:MarkdownDocument) {
        // Exercise the early-heading transition at the geometry that exposed
        // an exact TextKit line-boundary hit in the sidebar selection.
        controller.window?.setContentSize(NSSize(width:1900,height:1060))
        @MainActor func wait(_ remaining:Int,_ completion:@escaping()->Void) {
            guard remaining>0 else{fail("Outline did not settle: headings=\(controller.sidebar.debugHeadingCount), \(controller.preview.debugGeometry())")}
            if controller.sidebar.debugHeadingCount>80,controller.hasPreparedDocument,
               controller.preview.lastRevision==document.revision {completion()}
            else {DispatchQueue.main.asyncAfter(deadline:.now()+0.01){wait(remaining-1,completion)}}
        }
        wait(500) {
            check(!controller.isSidebarVisible,"Outline sidebar must be hidden initially")
            guard let sidebarButton=controller.window?.toolbar?.items.lazy.compactMap({$0.view as? NSButton}).first(where:{
                $0.action == #selector(EditorWindowController.toggleSidebar(_:))
                    && $0.bezelStyle == .toolbar && $0.isBordered
                    && $0.showsBorderOnlyWhileMouseInside
            }) else{fail("The window must keep an AppKit hover-revealed sidebar button in its toolbar")}
            sidebarButton.performClick(nil)
            check(controller.isSidebarVisible,"Sidebar toggle must reveal the outline")
            check(controller.sidebar.debugHeadingTitles.first=="Markato — a long example",
                "Outline must use parser-produced plain heading titles")
            @MainActor func verifyDeepJump() {
                let selected=controller.sidebar.debugHeading(containing:"Section 56")
                check(controller.sidebar.debugActivateHeading(containing:"Section 56"),"Missing deep outline heading")
                let expected=(document.source.string as NSString).range(of:"## Section 56 —").location
                check(selected?.range.location==expected,
                    "Outline heading range is wrong: expected=\(expected), heading=\(String(describing:selected))")
                @MainActor func waitForJump(_ remaining:Int) {
                    guard remaining>0 else{fail("Deep outline jump did not settle: \(controller.preview.debugGeometry())")}
                    if controller.source.visibleSourceRange.location<=expected,
                       NSMaxRange(controller.source.visibleSourceRange)>expected,
                       controller.preview.coversSourceViewport,
                       let selected,
                       controller.sidebar.debugSelectedHeadingID==selected.id,
                       let sourceY=controller.source.debugRenderedViewportY(for:expected),
                       let previewY=controller.preview.debugHeadingViewportY(containing:"Section 56"),
                       abs(sourceY-controller.source.alignmentOffset)<1,
                       abs(previewY-sourceY)<2 {
                        check(!controller.preview.displaysCompleteDocument,
                            "Background completion must retain a bounded preview presentation")
                        controller.toggleSidebar(nil)
                        check(!controller.isSidebarVisible,"Sidebar toggle must collapse the outline")
                        controller.toggleSidebar(nil)
                        check(controller.isSidebarVisible,"Sidebar toggle must restore the outline")
                        print("OUTLINE INTEGRATION PASSED: early and deep headings, shared reading-anchor jump, stable selection, bounded preview, collapse and restore")
                        fflush(nil);_exit(EXIT_SUCCESS)
                    }
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForJump(remaining-1)}
                }
                waitForJump(500)
            }
            let early=controller.sidebar.debugHeading(containing:"A few expressions")
            check(controller.sidebar.debugActivateHeading(containing:"A few expressions"),"Missing early outline heading")
            let expectedEarly=(document.source.string as NSString).range(of:"## A few expressions").location
            check(early?.range.location==expectedEarly,
                "Early outline heading range is wrong: expected=\(expectedEarly), heading=\(String(describing:early))")
            @MainActor func waitForEarlyJump(_ remaining:Int) {
                guard remaining>0 else {
                    fail("Early outline selection did not settle: selected=\(String(describing:controller.sidebar.debugSelectedHeadingID)), expected=\(String(describing:early?.id)), anchor=\(controller.source.alignmentAnchor), heading=\(expectedEarly), \(controller.preview.debugGeometry())")
                }
                if controller.preview.coversSourceViewport,
                   let early,
                   controller.sidebar.debugSelectedHeadingID==early.id,
                   let sourceY=controller.source.debugRenderedViewportY(for:expectedEarly),
                   let previewY=controller.preview.debugHeadingViewportY(containing:"A few expressions"),
                   abs(sourceY-controller.source.alignmentOffset)<1,
                   abs(previewY-sourceY)<2 {
                    verifyDeepJump();return
                }
                DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForEarlyJump(remaining-1)}
            }
            waitForEarlyJump(500)
        }
    }
    private static func verifyBlockCommentAnchorEditing(_ controller:EditorWindowController,
                                                         document:MarkdownDocument) {
        let fixture="The local image below is bundled with the app, so it works offline. Its short source line occupies much less space than its preview. Try scrolling slowly across this section and changing pane widths.\n"
        document.replace(NSRange(location:0,length:document.source.count),with:fixture)
        @MainActor func waitForFixture(_ remaining:Int) {
            guard remaining>0 else{fail("Block-comment fixture did not settle")}
            if controller.preview.lastRevision==document.revision {
                let word=(document.source.string as NSString).range(of:"image")
                let point=NSRange(location:word.location+3,length:0)
                controller.debugBeginAddComment(selection:point)
                controller.debugSetCommentPopoverText("comment")
                check(controller.debugPressCommentReturn(shift:false),"Could not create block comment")
                waitForComment(500);return
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForFixture(remaining-1)}
        }
        @MainActor func waitForComment(_ remaining:Int) {
            guard remaining>0 else{fail("Block comment did not settle")}
            if controller.debugComments.count==1,
               controller.debugComments[0].comment.anchor.exact.isEmpty {
                let word=(document.source.string as NSString).range(of:"image")
                let insertion=word.location+3
                controller.source.textView.setSelectedRange(NSRange(location:insertion,length:0))
                controller.source.textView.insertText("x",replacementRange:NSRange(location:insertion,length:0))
                waitForEdit(500,insertion:insertion,expected:"imaxge",thenInsert:true);return
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForComment(remaining-1)}
        }
        @MainActor func waitForEdit(_ remaining:Int,insertion:Int,expected:String,thenInsert:Bool) {
            guard remaining>0 else{fail("Block comment widened to paragraph text after editing")}
            let source=document.source.string
            let record="<!-- comment | \"\" | \(MarkdownComments.marker) -->"
            if source.contains(expected),source.contains(record),
               controller.source.textView.string==source,
               let comment=controller.debugComments.first,
               comment.comment.anchor.exact.isEmpty,
               comment.anchorRange.map({NSLocationInRange(insertion,$0)})==true {
                if thenInsert {
                    let next=insertion+1
                    controller.source.textView.setSelectedRange(NSRange(location:next,length:0))
                    controller.source.textView.insertText("x",replacementRange:NSRange(location:next,length:0))
                    waitForEdit(500,insertion:next,expected:"imaxxge",thenInsert:false);return
                }
                print("BLOCK COMMENT ANCHOR INTEGRATION PASSED: paragraph edits preserve the empty selector")
                fflush(nil);_exit(EXIT_SUCCESS)
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                waitForEdit(remaining-1,insertion:insertion,expected:expected,thenInsert:thenInsert)
            }
        }
        waitForFixture(500)
    }

    private static func verifyInlineCommentAnchorEditing(_ controller:EditorWindowController,
                                                          document:MarkdownDocument) {
        let fixture="The local image below is bundled with the app, so it works offline. Its short source line occupies much less space than its preview. Try scrolling slowly across this section and changing pane widths.\n"
        document.replace(NSRange(location:0,length:document.source.count),with:fixture)
        @MainActor func waitForFixture(_ remaining:Int) {
            guard remaining>0 else{fail("Inline-comment fixture did not settle")}
            if controller.preview.lastRevision==document.revision {
                let selection=(document.source.string as NSString).range(of:"local image")
                controller.debugBeginAddComment(selection:selection)
                controller.debugSetCommentPopoverText("comment")
                check(controller.debugPressCommentReturn(shift:false),"Could not create inline comment")
                waitForComment(500);return
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForFixture(remaining-1)}
        }
        @MainActor func waitForComment(_ remaining:Int) {
            guard remaining>0 else{fail("Inline comment did not settle")}
            if controller.debugComments.first?.comment.anchor.exact=="local image" {
                let word=(document.source.string as NSString).range(of:"image")
                let insertion=word.location+3
                controller.source.textView.setSelectedRange(NSRange(location:insertion,length:0))
                controller.source.textView.insertText("x",replacementRange:NSRange(location:insertion,length:0))
                waitForEdit(500,insertion:insertion,expected:"local imaxge",thenInsert:true);return
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForComment(remaining-1)}
        }
        @MainActor func waitForEdit(_ remaining:Int,insertion:Int,expected:String,thenInsert:Bool) {
            guard remaining>0 else {
                let actual=controller.debugComments.first?.comment.anchor.exact ?? "<missing>"
                fail("Inline selector widened after editing: expected=\(expected), actual=\(actual)")
            }
            let source=document.source.string
            if let comment=controller.debugComments.first,
               comment.comment.anchor.exact==expected,
               comment.anchorRange.map({(source as NSString).substring(with:$0)==expected})==true,
               source.contains(MarkdownComments.serialize(comment.comment,newline:document.newline)),
               controller.source.textView.string==source {
                if thenInsert {
                    let next=insertion+1
                    controller.source.textView.setSelectedRange(NSRange(location:next,length:0))
                    controller.source.textView.insertText("x",replacementRange:NSRange(location:next,length:0))
                    waitForEdit(500,insertion:next,expected:"local imaxxge",thenInsert:false);return
                }
                print("INLINE COMMENT ANCHOR INTEGRATION PASSED: local image -> local imaxxge stays precise")
                fflush(nil);_exit(EXIT_SUCCESS)
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                waitForEdit(remaining-1,insertion:insertion,expected:expected,thenInsert:thenInsert)
            }
        }
        waitForFixture(500)
    }

    private static func verifyCommentMarkupAnchorEditing(_ controller:EditorWindowController,
                                                          document:MarkdownDocument) {
        let fixture="The path follows a stream through open woodland. Morning light catches the leaves.\n"
        document.replace(NSRange(location:0,length:document.source.count),with:fixture)
        let web=controller.preview.previewView
        @MainActor func waitForFixture(_ remaining:Int) {
            guard remaining>0 else{fail("Comment-markup fixture did not settle")}
            if controller.preview.lastRevision==document.revision {
                let selection=(document.source.string as NSString).range(
                    of:"follows a stream through open woodland")
                controller.debugBeginAddComment(selection:selection)
                controller.debugSetCommentPopoverText("Keep this precise")
                check(controller.debugPressCommentReturn(shift:false),"Could not create markup comment")
                waitForStage(500,stage:0);return
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForFixture(remaining-1)}
        }
        @MainActor func insertStar(before:Bool) {
            let word=(document.source.string as NSString).range(of:"stream")
            let location=before ? word.location:NSMaxRange(word)
            controller.source.textView.setSelectedRange(NSRange(location:location,length:0))
            controller.source.textView.insertText("*",replacementRange:NSRange(location:location,length:0))
        }
        @MainActor func waitForStage(_ remaining:Int,stage:Int) {
            guard remaining>0 else {
                let comment=controller.debugComments.first?.comment
                let raw=comment?.anchor.exact ?? "<missing>"
                let rendered=comment?.anchor.renderedExact ?? "<none>"
                let blocks=web.debugCount("[data-markato-comment-block]")
                let marks=web.debugCount(".markato-comment-highlight")
                fail("Markup comment stage \(stage) did not stay precise: raw=\(raw), rendered=\(rendered), blocks=\(blocks), marks=\(marks)")
            }
            let exact=["follows a stream through open woodland",
                "follows a *stream through open woodland",
                "follows a **stream through open woodland",
                "follows a **stream* through open woodland",
                "follows a **stream** through open woodland"][stage]
            if let value=controller.debugComments.first,
               value.comment.anchor.exact==exact,
               controller.preview.lastRevision==document.revision,
               document.source.string.contains(MarkdownComments.serialize(value.comment,newline:document.newline)),
               web.debugCount("[data-markato-comment-block]")==0,
               web.debugCount(".markato-comment-highlight")>0 {
                switch stage {
                case 0,1: insertStar(before:true)
                case 2,3: insertStar(before:false)
                default:
                    check(value.comment.anchor.renderedExact=="follows a stream through open woodland",
                        "Bold anchor did not retain a rendered-text selector")
                    guard let range=value.anchorRange else{fail("Bold comment lost its source range")}
                    let insertion=NSMaxRange(range)
                    controller.source.textView.setSelectedRange(NSRange(location:insertion,length:0))
                    controller.source.textView.insertText(" ",replacementRange:NSRange(location:insertion,length:0))
                    waitForEndBoundary(500,insertion:insertion,exact:exact);return
                }
                waitForStage(500,stage:stage+1);return
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForStage(remaining-1,stage:stage)}
        }
        @MainActor func waitForEndBoundary(_ remaining:Int,insertion:Int,exact:String) {
            guard remaining>0 else {
                fail("Typing at the comment end leaked its yellow background onto the following space")
            }
            let source=document.source.string as NSString
            if let value=controller.debugComments.first,let range=value.anchorRange,
               value.comment.anchor.exact==exact,NSMaxRange(range)==insertion,
               insertion<source.length,source.substring(with:NSRange(location:insertion,length:1))==" ",
               controller.preview.lastRevision==document.revision,
               web.debugCount("[data-markato-comment-block]")==0,
               web.debugCount(".markato-comment-highlight")>0,
               controller.source.debugHasCommentBackground(at:insertion-1),
               !controller.source.debugHasCommentBackground(at:insertion) {
                let prefix="🟡 "
                controller.source.textView.setSelectedRange(NSRange(location:range.location,length:0))
                controller.source.textView.insertText(prefix,
                    replacementRange:NSRange(location:range.location,length:0))
                waitForStartBoundary(500,prefix:prefix,previous:exact);return
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                waitForEndBoundary(remaining-1,insertion:insertion,exact:exact)
            }
        }
        @MainActor func waitForStartBoundary(_ remaining:Int,prefix:String,previous:String) {
            guard remaining>0 else {
                let value=controller.debugComments.first
                let range=value?.anchorRange
                let end=range.map(NSMaxRange) ?? -1
                let raw=value?.comment.anchor.exact ?? "<missing>"
                let rendered=value?.comment.anchor.renderedExact ?? "<none>"
                let blocks=web.debugCount("[data-markato-comment-block]")
                let marks=web.debugCount(".markato-comment-highlight")
                let firstBG=range.map{controller.source.debugHasCommentBackground(at:$0.location)} ?? false
                let lastBG=end>0 ? controller.source.debugHasCommentBackground(at:end-1):false
                let afterBG=end>=0 ? controller.source.debugHasCommentBackground(at:end):false
                fail("Typing Unicode at the comment start did not join its anchor cleanly: raw=\(raw), rendered=\(rendered), range=\(String(describing:range)), revision=\(controller.preview.lastRevision)/\(document.revision), blocks=\(blocks), marks=\(marks), firstBG=\(firstBG), lastBG=\(lastBG), afterBG=\(afterBG)")
            }
            if let value=controller.debugComments.first,let range=value.anchorRange,
               value.comment.anchor.exact==prefix+previous,
               controller.preview.lastRevision==document.revision,
               document.source.string.contains(MarkdownComments.serialize(value.comment,newline:document.newline)),
               web.debugCount("[data-markato-comment-block]")==0,
               web.debugCount(".markato-comment-highlight")>0,
               controller.source.debugHasCommentBackground(at:range.location),
               controller.source.debugHasCommentBackground(at:NSMaxRange(range)-1),
               !controller.source.debugHasCommentBackground(at:NSMaxRange(range)) {
                print("COMMENT EDITING INTEGRATION PASSED: markup, UTF-16 start affinity, and clean end boundary")
                fflush(nil);_exit(EXIT_SUCCESS)
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                waitForStartBoundary(remaining-1,prefix:prefix,previous:previous)
            }
        }
        waitForFixture(500)
    }

    private static func verifyCommentSeparatorEdit(_ controller:EditorWindowController,
                                                    document:MarkdownDocument) {
        let first="The first paragraph carries enough identifying text for a stable endpoint."
        let second="The second paragraph closes the selected comment range unambiguously."
        let fixture=first+"\n\n"+second+"\n"
        document.replace(NSRange(location:0,length:document.source.count),with:fixture)
        @MainActor func waitForFixture(_ remaining:Int) {
            guard remaining>0 else{fail("Comment separator fixture did not settle")}
            guard controller.preview.lastRevision==document.revision else {
                DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForFixture(remaining-1)};return
            }
            let source=document.source.string as NSString
            let start=source.range(of:first).location,end=NSMaxRange(source.range(of:second))
            controller.debugBeginAddComment(selection:NSRange(location:start,length:end-start))
            controller.debugSetCommentPopoverText("separator-comment")
            check(controller.debugPressCommentReturn(shift:false),"Could not create separator comment")
            waitForComment(500)
        }
        @MainActor func waitForComment(_ remaining:Int) {
            guard remaining>0 else{fail("Multi-paragraph comment did not settle")}
            guard let value=controller.debugComments.first,
                  value.comment.body=="separator-comment",
                  controller.preview.lastRevision==document.revision else {
                DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForComment(remaining-1)};return
            }
            let source=document.source.string as NSString
            let separator=source.range(of:"\n\n",options:[],range:value.anchorRange ?? NSRange())
            check(separator.location != NSNotFound,"Comment anchor has no paragraph separator")
            controller.source.textView.setSelectedRange(NSRange(location:separator.location,length:1))
            controller.source.textView.insertText("",replacementRange:NSRange(location:separator.location,length:1))
            waitForJoined(700)
        }
        @MainActor func waitForJoined(_ remaining:Int) {
            guard remaining>0 else{fail("Deleting the paragraph separator did not settle")}
            guard let value=controller.debugComments.first,let range=value.anchorRange,
                  controller.preview.lastRevision==document.revision else {
                DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForJoined(remaining-1)};return
            }
            let anchor=(document.source.string as NSString).substring(with:range)
            guard !anchor.contains("\n\n") else {
                DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForJoined(remaining-1)};return
            }
            let record=(document.source.string as NSString).substring(with:value.recordRange)
            check(record.hasPrefix("<!-- separator-comment | \"") &&
                  record.contains(" ... ") && record.hasSuffix(" | "+MarkdownComments.marker+" -->"),
                "The updated record must contain only endpoint selectors and the comment")
            check(controller.preview.previewView.debugCount(".markato-comment-highlight")>0 ||
                  controller.preview.previewView.debugCount("[data-markato-comment-block]")>0,
                "The joined paragraph lost its preview comment highlight")
            print("COMMENT SEPARATOR INTEGRATION PASSED: joining paragraphs updates endpoints without persisted rendering mode")
            fflush(nil);_exit(EXIT_SUCCESS)
        }
        waitForFixture(500)
    }

    private static func verifyCommentOverlapPaint(_ controller:EditorWindowController,
                                                   document:MarkdownDocument) {
        let paragraph="The path follows a stream through open woodland. Morning light catches the leaves, and the water moves steadily over shallow stones. This paragraph has enough text to wrap over several lines in a narrow pane."
        let outer=(paragraph as NSString).range(of:paragraph)
        let contained=(paragraph as NSString).range(of:"open woodland. Morning light catches the leaves")
        let partial=(paragraph as NSString).range(of:"Morning light catches the leaves, and the water moves steadily over shallow")
        let comments=[
            MarkdownComments.comment(in:paragraph,selection:outer,body:"outer",author:""),
            MarkdownComments.comment(in:paragraph,selection:contained,body:"contained",author:""),
            MarkdownComments.comment(in:paragraph,selection:partial,body:"partial",author:"")
        ]
        // Store records in reverse anchor order. Bubble order is semantic and
        // must not inherit record/creation order.
        let fixture=paragraph+"\n\n"+comments.reversed().map{MarkdownComments.serialize($0)}
            .joined(separator:"\n\n")+"\n"
        document.replace(NSRange(location:0,length:document.source.count),with:fixture)

        func checkCoverage(_ phase:String) {
            let source=document.source.string as NSString
            check(controller.debugComments.count==3,"\(phase): expected three overlapping comments")
            for value in controller.debugComments {
                guard let range=value.anchorRange else{fail("\(phase): \(value.comment.body) lost its anchor")}
                var cursor=range.location
                while cursor<NSMaxRange(range) {
                    let unit=source.character(at:cursor)
                    if unit != 10 && unit != 13 {
                        check(controller.source.debugHasCommentBackground(at:cursor),
                            "\(phase): white character at \(cursor) inside \(value.comment.body) \(range)")
                    }
                    cursor += 1
                }
            }
        }

        let edits=[
            (needle:"open",offset:1,length:0,replacement:"oooo"),
            (needle:"Morning",offset:3,length:0,replacement:"xxxx"),
            (needle:"leaves",offset:1,length:2,replacement:"Z")
        ]
        @MainActor func applyEdit(_ index:Int) {
            if index==edits.count {
                checkCoverage("final")
                print("COMMENT OVERLAP PAINT INTEGRATION PASSED: contained and partial overlaps retain per-character coverage across insertions and replacement")
                fflush(nil);_exit(EXIT_SUCCESS)
            }
            let edit=edits[index],source=document.source.string as NSString
            let found=source.range(of:edit.needle)
            guard found.location != NSNotFound else{fail("Could not find overlap edit target \(edit.needle)")}
            let range=NSRange(location:found.location+edit.offset,length:edit.length)
            controller.source.textView.setSelectedRange(range)
            controller.source.textView.insertText(edit.replacement,replacementRange:range)
            waitForEdit(index,remaining:1000)
        }
        @MainActor func waitForEdit(_ index:Int,remaining:Int) {
            guard remaining>0 else{fail("Overlap paint edit \(index+1) did not settle")}
            guard controller.debugComments.count==3,
                  controller.preview.lastRevision==document.revision,
                  controller.source.textView.string==document.source.string else {
                DispatchQueue.main.asyncAfter(deadline:.now()+0.005){waitForEdit(index,remaining:remaining-1)}
                return
            }
            let revision=document.revision
            DispatchQueue.main.asyncAfter(deadline:.now()+0.03) {
                guard revision==document.revision,controller.preview.lastRevision==revision else {
                    waitForEdit(index,remaining:remaining-1);return
                }
                checkCoverage("edit \(index+1)")
                applyEdit(index+1)
            }
        }
        @MainActor func waitForSetup(_ remaining:Int) {
            guard remaining>0 else{fail("Overlap paint fixture did not settle")}
            if controller.debugComments.count==3,
               controller.preview.lastRevision==document.revision,
               Set(controller.debugComments.map{$0.comment.body})==Set(["outer","contained","partial"]) {
                checkCoverage("initial")
                let web=controller.preview.previewView
                let anchorOrdered=controller.debugComments.sorted {first,second in
                    let firstRange=first.anchorRange ?? NSRange(location:Int.max,length:0)
                    let secondRange=second.anchorRange ?? NSRange(location:Int.max,length:0)
                    if firstRange.location != secondRange.location {
                        return firstRange.location<secondRange.location
                    }
                    return NSMaxRange(firstRange)<NSMaxRange(secondRange)
                }
                let bubbles=anchorOrdered.compactMap {value in
                    web.debugRect(".markato-comment-bubble[data-comment-id=\"\(value.comment.id)\"]")
                }
                guard bubbles.count==3,let block=web.debugRect(".astra-preview-block"),
                      let paragraph=web.debugRect("p") else {
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForSetup(remaining-1)}
                    return
                }
                for bubble in bubbles {
                    check(abs(bubble.width-22)<0.5 && abs(bubble.height-22)<0.5,
                        "Overlapping comments must retain full-size bubble hit targets: \(bubble)")
                    check(bubble.minX>=block.minX-0.5 && bubble.maxX<=block.maxX+0.5 &&
                          bubble.minY>=block.minY-0.5 && bubble.maxY<=block.maxY+0.5,
                        "Comment bubble escaped its retained paint boundary: bubble=\(bubble), block=\(block)")
                    let textGap=paragraph.minX-bubble.maxX
                    check(textGap>=5.5 && textGap<=6.5,
                        "Comment bubble must keep the minimal six-point text gap: gap=\(textGap), bubble=\(bubble), paragraph=\(paragraph)")
                }
                for (first,second) in zip(bubbles,bubbles.dropFirst()) {
                    check(first.maxY<=second.minY-3.5,
                        "Overlapping comments produced colliding bubbles: \(first), \(second)")
                }
                check(click(web,selector:".markato-comment-bubble:nth-child(1)"),
                    "Could not open the first overlapping comment")
                @MainActor func waitForFirstPopover(_ popupRemaining:Int) {
                    guard popupRemaining>0 else{fail("First overlapping comment popup did not open")}
                    guard controller.debugCommentPopoverIsShown,
                          controller.debugCommentPopoverText==anchorOrdered[0].comment.body,
                          web.debugRect(".markato-comment-bubble:nth-child(2)") != nil else {
                        DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForFirstPopover(popupRemaining-1)}
                        return
                    }
                    check(moveMouse(web,selector:".markato-comment-bubble:nth-child(2)"),
                        "Could not hover a second bubble while its neighbor popup was open")
                    waitForOpenPopoverHover(200)
                }
                @MainActor func waitForOpenPopoverHover(_ hoverRemaining:Int) {
                    guard hoverRemaining>0 else{fail("Hovering a second bubble did not emphasize its source anchor while a popup was open")}
                    let id=anchorOrdered[1].comment.id
                    let bubble=".markato-comment-bubble[data-comment-id=\"\(id)\"].is-comment-hovered"
                    let highlight=".markato-comment-highlight[data-comment-id=\"\(id)\"].is-comment-hovered"
                    guard controller.debugCommentPopoverIsShown,
                          controller.debugCommentPopoverText==anchorOrdered[0].comment.body,
                          controller.source.debugHasHoveredCommentRange,
                          controller.source.debugSelectedCommentHasBorder,
                          web.debugCount(bubble)==1,web.debugCount(highlight)>0,
                          web.debugCount(".markato-comment-bubble.is-selected")==1 else {
                        DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForOpenPopoverHover(hoverRemaining-1)}
                        return
                    }
                    if let path=commentsScreenshotOutput,let content=controller.window?.contentView {
                        let url=URL(fileURLWithPath:path).deletingPathExtension()
                            .appendingPathExtension("open-hover.png")
                        content.layoutSubtreeIfNeeded()
                        do {try capture(content).png.write(to:url,options:.atomic)}
                        catch {fail("Could not write open-popup hover screenshot: \(error.localizedDescription)")}
                    }
                    controller.debugScheduleCommentOutsideClick()
                    check(click(web,selector:".markato-comment-bubble:nth-child(2)"),
                        "Could not click a second bubble while its neighbor popup was open")
                    waitForSecondPopover(200)
                }
                @MainActor func waitForSecondPopover(_ popupRemaining:Int) {
                    guard popupRemaining>0 else{fail("Clicking a second bubble did not directly replace the open popup")}
                    guard controller.debugCommentPopoverIsShown,
                          controller.debugCommentPopoverText==anchorOrdered[1].comment.body else {
                        DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForSecondPopover(popupRemaining-1)}
                        return
                    }
                    controller.debugScheduleCommentOutsideClick()
                    waitForOutsideDismissal(200)
                }
                @MainActor func waitForOutsideDismissal(_ popupRemaining:Int) {
                    guard popupRemaining>0 else{fail("Clicking outside did not close the comment popup")}
                    guard !controller.debugCommentPopoverIsShown,
                          !controller.source.debugHasSelectedCommentRange,
                          web.debugRect(".markato-comment-highlight") != nil else {
                        DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForOutsideDismissal(popupRemaining-1)}
                        return
                    }
                    check(moveMouse(web,selector:".markato-comment-highlight"),
                        "Could not hover a comment highlight")
                    waitForHover(200)
                }
                @MainActor func waitForHover(_ hoverRemaining:Int) {
                    guard hoverRemaining>0 else{fail("Hovered comment highlight did not outline one bubble")}
                    guard web.debugCount(".markato-comment-bubble.is-comment-hovered")==1,
                          web.debugCount(".markato-comment-highlight.is-comment-hovered")>0,
                          controller.source.debugHasSelectedCommentRange,
                          controller.source.debugSelectedCommentHasBorder else {
                        DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForHover(hoverRemaining-1)}
                        return
                    }
                    @MainActor func finishHoverCheck() {
                        check(moveMouse(web,to:NSPoint(x:web.bounds.maxX-2,y:web.bounds.maxY-2)),
                            "Could not leave the comment highlight")
                        @MainActor func waitForHoverClear(_ clearRemaining:Int) {
                            guard clearRemaining>0 else{fail("Preview comment hover did not clear all three surfaces")}
                            if web.debugCount(".markato-comment-bubble.is-comment-hovered")==0,
                               web.debugCount(".markato-comment-highlight.is-comment-hovered")==0,
                               !controller.source.debugHasSelectedCommentRange {
                                check(moveMouse(web,selector:".markato-comment-bubble:nth-child(2)"),
                                    "Could not hover a comment bubble")
                                waitForBubbleHover(200);return
                            }
                            DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                                waitForHoverClear(clearRemaining-1)
                            }
                        }
                        waitForHoverClear(200)
                    }
                    @MainActor func waitForBubbleHover(_ hoverRemaining:Int) {
                        guard hoverRemaining>0 else{fail("Comment bubble hover did not highlight all three surfaces")}
                        let id=anchorOrdered[1].comment.id
                        let bubble=".markato-comment-bubble[data-comment-id=\"\(id)\"].is-comment-hovered"
                        let highlight=".markato-comment-highlight[data-comment-id=\"\(id)\"].is-comment-hovered"
                        guard controller.source.debugHasSelectedCommentRange,
                              controller.source.debugSelectedCommentHasBorder,
                              web.debugCount(bubble)==1,web.debugCount(highlight)>0 else {
                            DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForBubbleHover(hoverRemaining-1)}
                            return
                        }
                        check(moveMouse(web,to:NSPoint(x:web.bounds.maxX-2,y:web.bounds.maxY-2)),
                            "Could not leave the comment bubble")
                        waitForBubbleHoverClear(200)
                    }
                    @MainActor func waitForBubbleHoverClear(_ clearRemaining:Int) {
                        guard clearRemaining>0 else{fail("Comment bubble hover did not clear all three surfaces")}
                        guard !controller.source.debugHasSelectedCommentRange,
                              web.debugCount(".markato-comment-bubble.is-comment-hovered")==0,
                              web.debugCount(".markato-comment-highlight.is-comment-hovered")==0 else {
                            DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForBubbleHoverClear(clearRemaining-1)}
                            return
                        }
                        guard let offset=anchorOrdered[1].anchorRange?.location else {
                            fail("Second overlapping comment lost its source anchor")
                        }
                        controller.source.debugHoverComment(at:offset)
                        waitForSourceHover(200)
                    }
                    @MainActor func waitForSourceHover(_ hoverRemaining:Int) {
                        guard hoverRemaining>0 else{fail("Source comment hover did not highlight all three surfaces")}
                        let id=anchorOrdered[1].comment.id
                        let bubble=".markato-comment-bubble[data-comment-id=\"\(id)\"].is-comment-hovered"
                        let highlight=".markato-comment-highlight[data-comment-id=\"\(id)\"].is-comment-hovered"
                        guard controller.source.debugHasSelectedCommentRange,
                              controller.source.debugSelectedCommentHasBorder,
                              web.debugCount(bubble)==1,web.debugCount(highlight)>0 else {
                            DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForSourceHover(hoverRemaining-1)}
                            return
                        }
                        controller.source.debugHoverComment(at:nil)
                        waitForSourceHoverClear(200)
                    }
                    @MainActor func waitForSourceHoverClear(_ clearRemaining:Int) {
                        guard clearRemaining>0 else{fail("Source comment hover did not clear all three surfaces")}
                        if !controller.source.debugHasSelectedCommentRange,
                           web.debugCount(".markato-comment-bubble.is-comment-hovered")==0,
                           web.debugCount(".markato-comment-highlight.is-comment-hovered")==0 {
                            applyEdit(0);return
                        }
                        DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                            waitForSourceHoverClear(clearRemaining-1)
                        }
                    }
                    if let path=commentsScreenshotOutput,let content=controller.window?.contentView {
                        // The DOM class changes synchronously; retained pixels
                        // publish on the following paint. Capture that paint,
                        // not the bitmap from immediately before the hover.
                        DispatchQueue.main.asyncAfter(deadline:.now()+0.05) {
                            content.layoutSubtreeIfNeeded()
                            do {try capture(content).png.write(to:URL(fileURLWithPath:path),options:.atomic)}
                            catch {fail("Could not write overlapping-comment screenshot: \(error.localizedDescription)")}
                            print("COMMENT COLLISION SCREENSHOT: \(path)")
                            finishHoverCheck()
                        }
                        return
                    }
                    finishHoverCheck()
                }
                waitForFirstPopover(200);return
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForSetup(remaining-1)}
        }
        waitForSetup(1000)
    }

    private static func verifyCommentOverlapSequence(_ controller:EditorWindowController,
                                                      document:MarkdownDocument) {
        let first="The path follows a stream through open woodland. Morning light catches the leaves."
        let second="This is a second paragraph with enough distinct material to make a multi-block anchor."
        let third="A final paragraph remains outside both comments."
        let fixture="# Section\n\n\(first)\n\n\(second)\n\n\(third)\n"
        document.replace(NSRange(location:0,length:document.source.count),with:fixture)

        @MainActor func waitForFixture(_ remaining:Int) {
            guard remaining>0 else{fail("Overlap-sequence fixture did not settle")}
            guard controller.preview.lastRevision==document.revision else {
                DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForFixture(remaining-1)};return
            }
            let text=document.source.string as NSString
            let start=text.range(of:first).location
            let end=NSMaxRange(text.range(of:second))
            controller.debugBeginAddComment(selection:NSRange(location:start,length:end-start))
            controller.debugSetCommentPopoverText("outer-comment")
            check(controller.debugPressCommentReturn(shift:false),"Could not create the outer comment")
            waitForOuter(500)
        }
        @MainActor func waitForOuter(_ remaining:Int) {
            guard remaining>0 else{fail("Outer multi-paragraph comment did not settle")}
            guard controller.debugComments.count==1,
                  let outer=controller.debugComments.first,
                  outer.comment.body=="outer-comment",
                  controller.preview.lastRevision==document.revision else {
                DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForOuter(remaining-1)};return
            }
            let inserted="lksjdflkjsdf\n"
            guard let location=outer.anchorRange?.location else{fail("Outer comment lost its anchor")}
            controller.source.textView.setSelectedRange(NSRange(location:location,length:0))
            controller.source.textView.insertText(inserted,
                replacementRange:NSRange(location:location,length:0))
            // Deliberately submit before the asynchronous regional parse can
            // publish the new paragraph geometry. This is the reported race.
            controller.debugBeginAddComment(selection:NSRange(location:location,
                length:inserted.utf16.count-1))
            controller.debugSetCommentPopoverText("new-line-comment")
            check(controller.debugPressCommentReturn(shift:false),"Could not submit the inserted-line comment")
            waitForNested(700,inserted:inserted)
        }
        @MainActor func waitForNested(_ remaining:Int,inserted:String) {
            guard remaining>0 else {
                fail("Inserted-line comment did not settle: comments=\(controller.debugComments), reparsed=\(MarkdownComments.records(in:document.source.string)), source=\(document.source.string)")
            }
            let values=controller.debugComments
            guard values.count==2,
                  let line=values.first(where:{$0.comment.body=="new-line-comment"}),
                  let outer=values.first(where:{$0.comment.body=="outer-comment"}),
                  line.comment.anchor.exact=="lksjdflkjsdf",
                  controller.preview.lastRevision==document.revision else {
                DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                    waitForNested(remaining-1,inserted:inserted)
                };return
            }
            guard let outerRange=outer.anchorRange,let lineRange=line.anchorRange else {
                fail("A comment lost its source anchor")
            }
            check(!outer.comment.anchor.exact.contains(MarkdownComments.marker),
                "The nested record must not become part of the outer selector")
            check(line.recordRange.location>=NSMaxRange(outerRange),
                "The nested record must be placed after the enclosing multi-block anchor")
            check((document.source.string as NSString).substring(with:lineRange)=="lksjdflkjsdf",
                "The inserted-line anchor widened beyond the selected line")
            let source=document.source.string as NSString
            for anchor in [outerRange,lineRange] {
                var cursor=anchor.location
                while cursor<NSMaxRange(anchor) {
                    let unit=source.character(at:cursor)
                    if unit==10 || unit==13 {
                        check(!controller.source.debugHasCommentBackground(at:cursor),
                            "Line terminator at \(cursor) in anchor \(anchor) must not carry comment background to the right margin")
                    }
                    cursor += 1
                }
            }
            check(controller.source.debugHasCommentBackground(at:outerRange.location),
                "Outer comment highlight was missing before editing another comment")
            controller.source.debugResetCommentHighlightMutations()
            let body=source.range(of:"new-line-comment")
            check(body.location != NSNotFound,"Could not find the editable comment body")
            controller.source.textView.setSelectedRange(NSRange(location:NSMaxRange(body),length:0))
            controller.source.textView.insertText("!",replacementRange:NSRange(location:NSMaxRange(body),length:0))
            waitForBodyEdit(500,outerStart:outerRange.location)
        }
        @MainActor func waitForBodyEdit(_ remaining:Int,outerStart:Int) {
            guard remaining>0 else{
                fail("Comment-body edit did not settle: comments=\(controller.debugComments), reparsed=\(MarkdownComments.records(in:document.source.string)), source=\(document.source.string)")
            }
            guard controller.debugComments.contains(where:{$0.comment.body=="new-line-comment!"}) else {
                DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                    waitForBodyEdit(remaining-1,outerStart:outerStart)
                };return
            }
            guard let outer=controller.debugComments.first(where:{$0.comment.body=="outer-comment"}),
                  let outerRange=outer.anchorRange else{fail("Outer comment disappeared after editing another comment")}
            let unrelated=controller.source.debugCommentHighlightMutationRanges.contains {
                NSIntersectionRange($0,outerRange).length>0
            }
            check(!unrelated,"Editing one comment must not repaint an unrelated comment")
            check(controller.source.debugHasCommentBackground(at:outerRange.location),
                "Outer comment highlight disappeared during another comment's edit")
            print("COMMENT OVERLAP INTEGRATION PASSED: stale-parse insertion, nested records, newline paint, and unrelated-highlight stability")
            fflush(nil);_exit(EXIT_SUCCESS)
        }
        waitForFixture(500)
    }

    private static func verifyCommentBoundary(_ controller:EditorWindowController,document:MarkdownDocument) {
        let original="First line\nFinal character."
        controller.source.showsCommentSource=false
        document.setInitialText(original)
        guard let menu=NSApp.mainMenu?.item(withTitle:"Edit")?.submenu,
              let item=menu.item(withTitle:"Add Comment"),let action=item.action else {
            fail("Edit menu must contain Add Comment")
        }
        check(action == #selector(AppDelegate.addComment(_:)) && item.target === NSApp.delegate,
            "Add Comment menu item must route to the active document")
        check(item.keyEquivalent.lowercased()=="m" && item.keyEquivalentModifierMask == [.command,.shift],
            "Add Comment must expose Shift-Command-M in the menu")
        let finalCharacter=NSRange(location:original.utf16.count-1,length:1)
        func waitForInitialLayout(_ remaining:Int) {
            guard remaining>0 else{fail("Comment boundary fixture did not settle")}
            if controller.preview.lastRevision==document.revision {
                controller.debugBeginAddComment(selection:finalCharacter)
                check(controller.debugCommentPopoverIsShown,"Final character of an uncommented paragraph must accept a comment")
                controller.debugSetCommentPopoverText("Existing comment")
                check(controller.debugPressCommentReturn(shift:false),"Could not save boundary comment")
                waitForRecord(500);return
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForInitialLayout(remaining-1)}
        }
        func waitForRecord(_ remaining:Int) {
            guard remaining>0 else{fail("Boundary comment record did not settle")}
            if controller.debugComments.count==1,let fold=controller.source.hiddenCommentSourceRanges.first {
                let view=controller.source.textView
                controller.window?.makeFirstResponder(view)
                // Represent the native range for a selection reaching the
                // visible paragraph end, including its zero-width trailing run.
                view.setSelectedRange(controller.debugComments[0].recordRange)
                check(!controller.validateMenuItem(item),"A selection containing only hidden metadata must not accept a comment")
                view.setSelectedRange(NSRange(location:finalCharacter.location,
                    length:NSMaxRange(fold)-finalCharacter.location))
                check(NSIntersectionRange(view.selectedRange(),finalCharacter).length==1,
                    "Native selection must include the paragraph's final character")
                check(NSIntersectionRange(view.selectedRange(),controller.debugComments[0].recordRange).length>0,
                    "Boundary regression must exercise a native selection extending into hidden source")
                check(controller.validateMenuItem(item),"Add Comment must stay enabled when the native selection includes hidden trailing metadata")
                check(NSApp.sendAction(action,to:item.target,from:item),"Add Comment menu action was not dispatched")
                check(controller.debugCommentPopoverIsShown,"Add Comment menu must open the editor at the final character")
                controller.source.debugBeginSourceClick()
                controller.window?.makeFirstResponder(view)
                guard let event=NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[.command,.shift],
                    timestamp:0,windowNumber:controller.window?.windowNumber ?? 0,context:nil,
                    characters:"M",charactersIgnoringModifiers:"m",isARepeat:false,keyCode:46) else {fail("Could not create shortcut event")}
                menu.update()
                check(NSApp.mainMenu!.performKeyEquivalent(with:event),"Shift-Command-M must invoke Add Comment")
                check(controller.debugCommentPopoverIsShown,"Shortcut must open the comment editor at the paragraph boundary")
                controller.debugSetCommentPopoverText("Boundary comment")
                check(controller.debugPressCommentReturn(shift:false),"Could not save second boundary comment")
                waitForSecondRecord(500);return
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForRecord(remaining-1)}
        }
        func waitForSecondRecord(_ remaining:Int) {
            guard remaining>0 else{fail("Second boundary comment was not saved")}
            if controller.debugComments.count==2 {
                let value=controller.debugComments.first{$0.comment.body=="Boundary comment"}
                check(value?.comment.anchor.exact==".","Boundary comment must anchor to visible text, not hidden source")
                print("COMMENT BOUNDARY PASSED: native final-character selection, Edit menu, Shift-Command-M and visible-text anchor")
                fflush(nil);_exit(EXIT_SUCCESS)
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForSecondRecord(remaining-1)}
        }
        waitForInitialLayout(500)
    }

    private static func verifyCommentInsertionStability() {
        for newline in ["\n","\r\n"] {
            for suffix in ["",newline,newline+newline+"Following paragraph",newline+"# Heading"] {
                let paragraph="First line"+newline+"Last line 🧮"
                let original=paragraph+suffix
                for boundaryAdvance in suffix.hasPrefix(newline) ? [0,newline.utf16.count]:[0] {
                    let doc=MarkdownDocument();fixtureDocuments.append(doc);doc.setInitialText(original)
                    let model=PreparedDocument(),editor=SourceEditor(document:doc,prepared:model)
                    let window=NSWindow(contentRect:NSRect(x:0,y:0,width:520,height:400),styleMask:[.titled],backing:.buffered,defer:false)
                    window.contentView=editor;editor.frame=window.contentLayoutRect;editor.layoutSubtreeIfNeeded()
                    doc.edited={selection,_,edit in editor.documentEdited(selection:selection,edit:edit)}
                    let manager=editor.textView.layoutManager!,container=editor.textView.textContainer!
                    manager.ensureLayout(for:container)
                    let originalHeight=max(manager.usedRect(for:container).maxY,manager.extraLineFragmentRect.maxY)
                    let originalOrigin=editor.viewportOrigin
                    var publications=0
                    func assertStable(_ stage:String) {
                        manager.ensureLayout(for:container)
                        var visible=editor.textView.string
                        for fold in editor.hiddenCommentSourceRanges.reversed() {
                            visible=(visible as NSString).replacingCharacters(in:fold,with:"")
                        }
                        check(visible==original,"Comment insertion must never publish changed visible text: \(stage), suffix=\(suffix.debugDescription)")
                        let height=max(manager.usedRect(for:container).maxY,manager.extraLineFragmentRect.maxY)
                        if abs(height-originalHeight)>=0.01 {
                            print("STABILITY",stage,"folds",editor.hiddenCommentSourceRanges,"extra",manager.extraLineFragmentRect)
                            manager.enumerateLineFragments(forGlyphRange:NSRange(location:0,length:manager.numberOfGlyphs)) {_,used,_,range,_ in
                                print("LINE",range,manager.characterRange(forGlyphRange:range,actualGlyphRange:nil),used)
                            }
                            fflush(nil)
                        }
                        check(abs(height-originalHeight)<0.01,"Comment insertion must never change native height: \(stage), \(originalHeight)->\(height), suffix=\(suffix.debugDescription)")
                        check(abs(editor.viewportOrigin-originalOrigin)<0.01,"Comment insertion must preserve the viewport: \(stage)")
                        check(model.sourceLayout.length==doc.source.count,"Inserted comment layout must cover source bytes: \(stage)")
                    }
                    editor.geometryChanged={publications += 1;assertStable("geometry publication")}
                    for _ in 0..<2 {
                        let location=paragraph.utf16.count+boundaryAdvance
                        let comment=MarkdownComments.comment(in:doc.source.string,selection:NSRange(location:0,length:paragraph.utf16.count),
                            body:"Note\n\n"+String(repeating:"Long body ",count:30),author:"")
                        let insertion=MarkdownComments.insertion(for:comment,in:doc.source.string,at:location,newline:newline)
                        doc.replace(NSRange(location:location,length:0),with:insertion,selection:NSRange(location:0,length:0))
                        assertStable("immediate insertion")
                        editor.setCommentRecordRanges(MarkdownComments.records(in:doc.source.string).map(\.recordRange))
                        assertStable("background reconciliation")
                    }
                    check(publications>=2,"Insertion regression must observe intermediate geometry publications")
                    editor.geometryChanged=nil
                    editor.showsCommentSource=true;editor.showsCommentSource=false
                    assertStable("show/hide round trip")
                    let comment=MarkdownComments.records(in:doc.source.string)[0]
                    var changed=comment.comment;changed.body="Changed body"
                    doc.replace(comment.recordRange,with:MarkdownComments.serialize(changed,newline:newline),selection:NSRange(location:0,length:0))
                    editor.setCommentRecordRanges(MarkdownComments.records(in:doc.source.string).map(\.recordRange))
                    assertStable("comment body edit")
                    for record in MarkdownComments.records(in:doc.source.string).reversed() {
                        guard let range=editor.insertedSourceRange(forCommentRecord:record.recordRange) else {fail("Inserted record lost its owned padding: suffix=\(suffix.debugDescription), boundary=\(boundaryAdvance), record=\(record.recordRange)")}
                        doc.replace(range,with:"",selection:NSRange(location:0,length:0))
                    }
                    check(doc.source.string==original,"Deleting inserted comments must restore the exact original spacing")
                }
            }
        }
    }

    private static func verifyCommentSource() {
        let suite="MarkatoCommentSourceCheck."+UUID().uuidString
        let defaults=UserDefaults(suiteName:suite)!
        CommentSourcePreferences.defaults=defaults
        check(!CommentSourcePreferences.isShown,"Comment source must default to hidden")
        verifyCommentInsertionStability()
        let newline="\r\n"
        let comment=MarkdownComments.comment(in:"Before 🧮",selection:NSRange(location:0,length:6),
            body:"First line\n\n"+String(repeating:"Long comment content. ",count:30)+"\nLast line",author:"")
        let record=MarkdownComments.serialize(comment,newline:newline)
        let text="Before 🧮"+newline+newline+record+newline+newline+"After"+newline+newline+record+newline+newline+"End"
        let doc=MarkdownDocument();fixtureDocuments.append(doc);doc.setInitialText(text)
        let model=PreparedDocument(),source=SourceEditor(document:doc,prepared:model)
        let window=NSWindow(contentRect:NSRect(x:0,y:0,width:520,height:400),styleMask:[.titled],backing:.buffered,defer:false)
        window.contentView=source;source.frame=window.contentLayoutRect;source.layoutSubtreeIfNeeded()
        doc.edited={selection,_,edit in source.documentEdited(selection:selection,edit:edit)}
        func refreshRecords() {source.setCommentRecordRanges(MarkdownComments.records(in:doc.source.string).map(\.recordRange))}
        refreshRecords()
        let secondDoc=MarkdownDocument();fixtureDocuments.append(secondDoc);secondDoc.setInitialText("Other window")
        let second=SourceEditor(document:secondDoc)
        func nativeY(_ offset:Int)->CGFloat {
            let manager=source.textView.layoutManager!
            manager.ensureLayout(forCharacterRange:NSRange(location:offset,length:1))
            return manager.lineFragmentUsedRect(forGlyphAt:manager.glyphIndexForCharacter(at:offset),effectiveRange:nil).minY
        }
        func validateLayout(_ stage:String) {
            check(model.sourceLayout.length==doc.source.count,"Folded layout must cover every source character: \(stage)")
            let manager=source.textView.layoutManager!
            manager.ensureLayout(for:source.textView.textContainer!)
            for offset in stride(from:0,to:doc.source.count,by:11) {
                check(abs(source.debugMeasuredPosition(for:offset)-nativeY(offset)-source.textView.textContainerInset.height)<0.01,
                    "Folded retained layout differs from native layout at \(offset): \(stage), cached=\(source.debugMeasuredPosition(for:offset)), native=\(nativeY(offset)), inset=\(source.textView.textContainerInset.height)")
            }
        }
        let after=(text as NSString).range(of:"After").location
        let hiddenY=nativeY(after)
        check(source.hiddenCommentSourceRanges.count==2,"Standalone records must be hidden")
        let first=source.hiddenCommentSourceRanges[0]
        let lineHeight=source.textView.layoutManager!.defaultLineHeight(for:source.textView.font!)
        check(abs(hiddenY-lineHeight*2)<1,"Hidden multiline comment must leave only ordinary paragraph spacing")
        validateLayout("initial")
        let revision=doc.revision
        let item=NSApp.mainMenu!.item(withTitle:"View")!.submenu!.item(withTitle:"Show Comment Source")!
        let app=NSApp.delegate as! AppDelegate
        app.toggleCommentSource(nil)
        check(app.validateMenuItem(item) && item.state == .on,"View menu must reflect source visibility")
        check(source.showsCommentSource && second.showsCommentSource && defaults.bool(forKey:CommentSourcePreferences.key),
            "Preference must persist and update all editors")
        check(source.hiddenCommentSourceRanges.isEmpty && nativeY(after)>hiddenY+lineHeight*3,"Showing source must restore readable comment rows")
        validateLayout("shown")
        let raw=MarkdownComments.records(in:text)[0].recordRange
        source.applyHighlights([SyntaxSpan(kind:"Emph",from:raw.location,to:NSMaxRange(raw))],in:raw)
        check(source.textView.layoutManager!.temporaryAttribute(.foregroundColor,atCharacterIndex:raw.location,effectiveRange:nil) as? NSColor == .secondaryLabelColor,
            "Comment source must remain muted after highlighting")
        app.toggleCommentSource(nil)
        check(app.validateMenuItem(item) && item.state == .off,"View menu must reflect hidden source")
        check(!second.showsCommentSource && nativeY(after)==hiddenY,"Hiding source must update every editor and restore compact geometry")
        check(doc.revision==revision && doc.source.string==text && source.textView.string==text,"Visibility must not modify document bytes or revision")
        validateLayout("hidden again")
        source.textView.setSelectedRange(NSRange(location:NSMaxRange(first),length:0))
        source.textView.deleteBackward(nil)
        check(doc.source.string==text && source.selection.location==first.location,"Backspace at hidden source must skip the entire record")
        source.textView.setSelectedRange(NSRange(location:first.location,length:0))
        let beforeForward=source.selection
        source.textView.moveForward(nil)
        check(source.selection.location==NSMaxRange(first),"Forward arrow must skip hidden source: before=\(beforeForward), after=\(source.selection), fold=\(first), live=\(source.hiddenCommentSourceRanges)")
        source.textView.moveBackward(nil)
        check(source.selection.location==first.location,"Backward arrow must skip hidden source")
        doc.replace(NSRange(location:0,length:0),with:"Prefix ")
        refreshRecords();validateLayout("model edit before records")
        let original=MarkdownComments.records(in:doc.source.string)[0]
        var changed=original.comment;changed.body="Updated\n\n"+String(repeating:"more content\n",count:30)
        doc.replace(original.recordRange,with:MarkdownComments.serialize(changed,newline:newline),selection:NSRange(location:0,length:0))
        refreshRecords();validateLayout("hidden record edit")
        check(source.hiddenCommentSourceRanges.count==2,"Editing comment UI must keep records hidden")
        source.textView.insertText("Native ",replacementRange:NSRange(location:0,length:0))
        DispatchQueue.main.asyncAfter(deadline:.now()+0.05) {
            refreshRecords();validateLayout("native edit before records")
            source.frame.size.width=380;source.layoutSubtreeIfNeeded();validateLayout("resize")
            source.fontSize=17;validateLayout("font size")
            let inline=MarkdownComments.records(in:doc.source.string)[0].recordRange
            doc.replace(NSRange(location:inline.location,length:0),with:"Inline ")
            refreshRecords()
            check(source.hiddenCommentSourceRanges.count==1,"Inline records must remain visible")
            validateLayout("standalone becomes inline")
            doc.replace(NSRange(location:0,length:doc.source.count),with:record+newline+newline+record+newline+newline+"Tail")
            refreshRecords();validateLayout("adjacent records at document start")
            check(source.hiddenCommentSourceRanges.count==1 && nativeY(doc.source.count-1)==0,
                "Adjacent comments at document start must collapse without a placeholder line: folds=\(source.hiddenCommentSourceRanges), y=\(nativeY(doc.source.count-1))")
            source.textView.setSelectedRange(NSRange(location:0,length:doc.source.count))
            source.textView.insertText("Visible replacement",replacementRange:source.selection)
            DispatchQueue.main.asyncAfter(deadline:.now()+0.05) {
                refreshRecords();validateLayout("replace selection spanning hidden records")
                check(doc.source.string=="Visible replacement" && source.hiddenCommentSourceRanges.isEmpty,
                    "Replacing a whole passage must remove its records and leave inserted prose visible")
                defaults.removePersistentDomain(forName:suite)
                CommentSourcePreferences.defaults = .standard
                print("COMMENT SOURCE PASSED: preference, menu, multiple editors, compact layout, color, navigation, deletion, CRLF/Unicode, edits, resize and inline fallback")
                fflush(nil);_exit(EXIT_SUCCESS)
            }
        }
    }

    // An async test callback can run after a comment command closed the
    // current undo group but before AppKit receives another keyboard event.
    private static func insertAfterCommentCommand(_ text:String,range:NSRange,
                                                   in controller:EditorWindowController,document:MarkdownDocument) {
        let undo=document.undoManager,beginsUndoGroup=undo?.groupingLevel==0
        if beginsUndoGroup {undo?.beginUndoGrouping()}
        controller.source.textView.insertText(text,replacementRange:range)
        if beginsUndoGroup {undo?.endUndoGrouping()}
    }

    private static func verifyComments(_ controller:EditorWindowController,document:MarkdownDocument) {
        controller.window?.setContentSize(commentsScreenshotOutput != nil
            ? NSSize(width:1400,height:820):NSSize(width:1760,height:1120))
        let source=document.source.string as NSString
        let selection=source.range(of:"This document is here to explore the editor. Scroll through both panes, resize the window, drag the divider, and edit a paragraph. **Bold**")
        check(selection.location != NSNotFound,"Comment fixture selection is missing")
        let body="""
        Could we make this introduction more concrete?

        Please mention what makes long-document editing feel fast, and link to the benchmark methodology.

        There is no length limit on this comment. Reviewers can include lists, code, or detailed revision notes.

        - Verify the claim
        - Add the link

        The sequence a--b stays valid.
        """
        controller.debugBeginAddComment(selection:selection)
        check(controller.debugCommentPopoverIsShown,"Adding a comment must open the inline yellow editor")
        check(controller.debugCommentPopoverEditorIsEditable,"The new-comment card must contain an editable text view")
        check(controller.debugComments.isEmpty,"Opening the editor must not store an empty draft")
        controller.debugSetCommentPopoverText(body)
        let originalGeometryChanged=controller.source.geometryChanged
        var insertionGeometryPublications=0
        controller.source.geometryChanged={
            if document.source.count>source.length {insertionGeometryPublications += 1}
            if !controller.source.showsCommentSource {
                var visible=controller.source.textView.string
                for fold in controller.source.hiddenCommentSourceRanges.reversed() {
                    visible=(visible as NSString).replacingCharacters(in:fold,with:"")
                }
                check(visible==source as String,"Adding a comment must not briefly publish the record or its padding")
            }
            originalGeometryChanged?()
        }
        check(controller.debugPressCommentReturn(shift:false),"Could not send Return to the comment editor")
        check(!controller.debugCommentPopoverIsShown,"Return must close the new-comment editor")
        @MainActor func waitForComment(_ remaining:Int) {
            guard remaining>0 else {
                let web=controller.preview.previewView
                let bubbles=web.debugCount(".markato-comment-bubble")
                let highlights=web.debugCount(".markato-comment-highlight")
                fail("Comment UI did not settle: comments=\(controller.sidebar.debugCommentCount), sourceRanges=\(controller.source.debugCommentRangeCount), bubbles=\(bubbles), highlights=\(highlights), \(controller.preview.debugGeometry())")
            }
            let web=controller.preview.previewView
            if controller.sidebar.debugCommentCount==1,controller.source.debugCommentRangeCount==1,
               controller.preview.lastRevision==document.revision,
               web.debugCount(".markato-comment-bubble")==1,
               web.debugCount(".markato-comment-highlight")>0 {
                controller.source.geometryChanged=originalGeometryChanged
                check(insertionGeometryPublications>0,"Comment UI test must observe insertion geometry before background parsing settles")
                check(!controller.isSidebarVisible,"Adding a comment must not reveal the sidebar")
                check(controller.sidebar.mode == .comments,"Adding a comment must select the Comments sidebar")
                check(controller.source.debugCommentRecordCount == 1,
                    "Each adjacent comment record must remain tracked in the source")
                let continuationHeight=controller.source.debugCommentMinimumLineHeight
                check((continuationHeight ?? 0)>10,
                    "Multiline comment continuations must remain readable (height=\(String(describing:continuationHeight)))")
                let text=document.source.string
                if !controller.source.showsCommentSource {
                    var visible=text
                    for fold in controller.source.hiddenCommentSourceRanges.reversed() {
                        visible=(visible as NSString).replacingCharacters(in:fold,with:"")
                    }
                    check(visible==source as String,"Adding a hidden comment must preserve the original paragraph spacing")
                }
                check(text.contains(MarkdownComments.marker),"The comment record must be stored in the Markdown source")
                guard let stored=controller.debugComments.first else{fail("Missing stored comment")}
                check(stored.comment.anchor.startExact?.hasPrefix("This document") == true &&
                      stored.comment.anchor.endExact?.contains("**Bold**") == true,
                    "A long adjacent record must carry readable start and end selectors")
                let serialized=MarkdownComments.serialize(stored.comment,newline:document.newline)
                check(serialized.hasPrefix("<!-- Could we make this introduction more concrete?") &&
                      serialized.contains(" ... ") && serialized.hasSuffix(" | "+MarkdownComments.marker+" -->"),
                    "The comment body must lead the source record and the compact anchor must follow it")
                check(text.contains("a-\\-b"),"Unsafe double hyphens must be escaped in the HTML comment")
                check(controller.sidebar.debugCommentSnippets.first?.hasPrefix("Could we make this introduction") == true,
                    "The sidebar must summarize the comment body")
                check(controller.sidebar.debugCommentSnippets.contains(where:{$0.contains("This document is here")}) == false,
                    "The sidebar must not repeat document text")
                guard let id=controller.debugComments.first?.comment.id else{fail("Missing stored comment")}
                if let comment=controller.debugComments.first {
                    check(comment.recordRange.location>=NSMaxRange(selection),
                        "The comment record must follow the block it discusses")
                    check(comment.recordRange.location<document.source.count-1,
                        "The comment record must be adjacent rather than stored in a footer")
                }
                controller.toggleSidebar(nil)
                check(controller.isSidebarVisible,"The sidebar must still open when explicitly requested")
                controller.sidebar.layoutSubtreeIfNeeded()
                check(controller.sidebar.debugCommentCardsFit,
                    "Sidebar comment cards and wrapped labels must remain inside their table cells")
                if CommandLine.arguments.contains("--integration-comment-source-preview") {
                    let originalCommentSourceVisibility=CommentSourcePreferences.isShown
                    controller.sidebar.debugSelectComment(id:id)
                    @MainActor func waitForSelectedPreview(_ remaining:Int) {
                        guard remaining>0 else {
                            fail("Selected comment preview did not settle before toggling source: \(controller.preview.debugGeometry())")
                        }
                        guard controller.preview.lastRevision==document.revision,
                              !controller.preview.hasPendingPresentation,
                              web.debugCount(".markato-comment-bubble.is-selected")==1 else {
                            DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                                waitForSelectedPreview(remaining-1)
                            }
                            return
                        }
                        let patchCount=controller.preview.patchCount
                        CommentSourcePreferences.isShown=true
                        @MainActor func waitForShownSource(_ shownRemaining:Int) {
                            guard shownRemaining>0 else {
                                fail("Showing comment source stranded the preview: \(controller.preview.debugGeometry())")
                            }
                            guard !controller.preview.isShowingLoadingState,
                                  controller.preview.lastRevision==document.revision else {
                                DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                                    waitForShownSource(shownRemaining-1)
                                }
                                return
                            }
                            check(controller.preview.patchCount==patchCount,
                                "Showing comment source must refresh only the scroll map, not rebuild the preview")
                            CommentSourcePreferences.isShown=false
                            @MainActor func waitForHiddenSource(_ hiddenRemaining:Int) {
                                guard hiddenRemaining>0 else {
                                    fail("Hiding comment source stranded the preview: \(controller.preview.debugGeometry())")
                                }
                                guard !controller.preview.isShowingLoadingState,
                                      controller.preview.lastRevision==document.revision else {
                                    DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                                        waitForHiddenSource(hiddenRemaining-1)
                                    }
                                    return
                                }
                                check(controller.preview.patchCount==patchCount,
                                    "Hiding comment source must refresh only the scroll map, not rebuild the preview")
                                CommentSourcePreferences.isShown=originalCommentSourceVisibility
                                print("COMMENT SOURCE PREVIEW PASSED: sidebar-visible show/hide refreshed only the scroll map")
                                fflush(nil);_exit(EXIT_SUCCESS)
                            }
                            waitForHiddenSource(500)
                        }
                        waitForShownSource(500)
                    }
                    waitForSelectedPreview(500)
                    return
                }
                if let path=commentsScreenshotOutput,let content=controller.window?.contentView {
                    @MainActor func waitForScreenshot(_ screenshotRemaining:Int) {
                        guard screenshotRemaining>0 else {
                            fail("Comment bubble did not settle after opening the sidebar: \(controller.preview.debugGeometry())")
                        }
                        content.layoutSubtreeIfNeeded()
                        guard controller.preview.lastRevision==document.revision,
                              web.debugRect(".markato-comment-bubble") != nil else {
                            DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                                waitForScreenshot(screenshotRemaining-1)
                            }
                            return
                        }
                        let url=URL(fileURLWithPath:path)
                        let previewURL=url.deletingPathExtension().appendingPathExtension("bubble.png")
                        do {try capture(content).png.write(to:previewURL,options:.atomic)}
                        catch {fail("Could not write comment-bubble screenshot: \(error.localizedDescription)")}
                        check(click(web,selector:".markato-comment-bubble"),
                            "Could not click the comment bubble at \(String(describing:web.debugRect(".markato-comment-bubble")))")
                        @MainActor func waitForSelectedScreenshot(_ selectedRemaining:Int) {
                            guard selectedRemaining>0 else {
                                fail("Selected comment visuals did not settle for screenshot")
                            }
                            guard controller.debugCommentPopoverIsShown,
                                  controller.source.debugHasSelectedCommentRange,
                                  web.debugCount(".markato-comment-highlight.is-selected")>0,
                                  web.debugCount(".markato-comment-bubble.is-selected")==1 else {
                                DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                                    waitForSelectedScreenshot(selectedRemaining-1)
                                }
                                return
                            }
                            guard let popover=controller.debugCommentPopoverView else{fail("Missing native comment popover view")}
                            content.layoutSubtreeIfNeeded()
                            popover.layoutSubtreeIfNeeded()
                            do {try capture(content).png.write(to:url,options:.atomic)}
                            catch {fail("Could not write comments screenshot: \(error.localizedDescription)")}
                            let popoverURL=url.deletingPathExtension().appendingPathExtension("popover.png")
                            do {try capture(popover).png.write(to:popoverURL,options:.atomic)}
                            catch {fail("Could not write comment popover screenshot: \(error.localizedDescription)")}
                            print("COMMENTS SCREENSHOT: \(path)")
                            print("COMMENT POPOVER SCREENSHOT: \(popoverURL.path)");fflush(nil);_exit(EXIT_SUCCESS)
                        }
                        waitForSelectedScreenshot(200)
                    }
                    waitForScreenshot(500)
                    return
                }
                check(!controller.sidebar.debugCommentTextIsSelectable,
                    "Sidebar comment-card text must not be selectable")
                let priorSourceSelection=NSRange(location:0,length:1)
                let collapsedSourceSelection=NSRange(location:NSMaxRange(priorSourceSelection),length:0)
                controller.source.textView.setSelectedRange(priorSourceSelection)
                controller.sidebar.debugSelectComment(id:id)
                check(controller.source.debugHasSelectedCommentRange,
                    "Clicking a sidebar comment must select and reveal its source anchor")
                check(controller.source.debugSelectedCommentHasBorder,
                    "Selecting a comment must frame its source anchor")
                check(controller.source.selection.length==0,
                    "Selecting a comment must not text-select its source anchor")
                check(controller.source.selection==collapsedSourceSelection,
                    "Selecting a comment must collapse the prior source selection in place")
                controller.sidebar.debugOpenSelectedComment()
                @MainActor func waitForTrackedPopover(_ remaining:Int) {
                    guard remaining>0 else {
                        let selectedBubbles=web.debugCount(".markato-comment-bubble.is-selected")
                        fail("Comment popover did not acquire its rendered bubble anchor: shown=\(controller.debugCommentPopoverIsShown), selectedBubbles=\(selectedBubbles), \(controller.preview.debugGeometry())")
                    }
                    if controller.debugCommentPopoverIsShown,
                       controller.preview.lastRevision==document.revision,
                       let bubble=controller.preview.debugSelectedCommentAnchor,
                       let positioning=controller.debugCommentPopoverPositioningRect {
                        check(controller.source.selection.length==0,
                            "Opening a comment popup must not text-select its source anchor: actual=\(controller.source.selection)")
                        check(abs(bubble.midX-positioning.midX)<0.5 && abs(bubble.midY-positioning.midY)<0.5,
                            "Comment popover must initially align with the rendered bubble: bubble=\(bubble), positioning=\(positioning)")
                        let originalY=bubble.minY
                        controller.preview.debugScrollViewport(by:20)
                        @MainActor func waitForMovedPopover(_ moveRemaining:Int) {
                            guard let moved=controller.preview.debugSelectedCommentAnchor,
                                  let movedPositioning=controller.debugCommentPopoverPositioningRect else {
                                fail("Visible comment popover disappeared while tracking a small scroll")
                            }
                            let movedWithPreview=moved.minY<originalY-1
                            let popoverCaughtUp=abs(moved.midX-movedPositioning.midX)<0.5 &&
                                abs(moved.midY-movedPositioning.midY)<0.5
                            if !movedWithPreview || !popoverCaughtUp {
                                guard moveRemaining>0 else {
                                    fail("Comment popover positioning did not follow the bubble while scrolling: bubble=\(moved), positioning=\(movedPositioning), raw=\(String(describing:web.debugRect(".markato-comment-bubble.is-selected"))), local=\(controller.preview.visibleWebRange.lowerBound), clip=\(controller.preview.clipOrigin)")
                                }
                                DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                                    waitForMovedPopover(moveRemaining-1)
                                }
                                return
                            }
                            controller.preview.debugScrollViewport(by:controller.preview.bounds.height)
                            DispatchQueue.main.asyncAfter(deadline:.now()+0.05) {
                                check(!controller.debugCommentPopoverIsShown,
                                    "Comment popover must close when its bubble leaves the viewport")
                                controller.debugClearCommentSelection()
                                resolveComment()
                            }
                        }
                        DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {waitForMovedPopover(200)}
                        return
                    }
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForTrackedPopover(remaining-1)}
                }
                @MainActor func waitForSidebarPopover(_ remaining:Int) {
                    guard remaining>0 else{fail("Double-clicking a sidebar comment did not open its popup")}
                    if controller.debugCommentPopoverIsShown {
                        check(controller.debugCommentPopoverEditorIsEditable,
                            "An existing comment popup must be editable")
                        check(controller.debugCommentPopoverCanDelete,
                            "An existing comment popup must contain its delete button")
                        guard let editorView=controller.debugCommentPopoverEditorView else {
                            fail("Existing comment popup is missing its editor view")
                        }
                        editorView.layoutSubtreeIfNeeded()
                        let editorPixels=capture(editorView)
                        check(editorView.bounds.width>100 && editorView.bounds.width<400 && editorView.bounds.height>100,
                            "Comment editor must have a visible document frame: bounds=\(editorView.bounds), container=\(String(describing:controller.debugCommentPopoverTextContainerWidth))")
                        check((controller.debugCommentPopoverTextContainerWidth ?? .greatestFiniteMagnitude)
                                <= editorView.bounds.width+1,
                            "Comment editor text must wrap within the yellow card")
                        check(editorPixels.inkRows.reduce(0,+)>20,
                            "Existing comment text must paint visibly inside the popup")
                        controller.debugSetCommentPopoverText(body)
                        check(controller.debugPressCommentReturn(shift:true),
                            "Could not send Shift-Return to the comment editor")
                        check(controller.debugCommentPopoverIsShown,
                            "Shift-Return must keep the comment editor open")
                        check(controller.debugCommentPopoverText == body+"\n",
                            "Shift-Return must insert a newline in the comment body")
                        let editedBody=body+"\nEdited in place."
                        controller.debugSetCommentPopoverText(editedBody)
                        check(controller.debugPressCommentReturn(shift:false),
                            "Could not save the edited comment with Return")
                        check(!controller.debugCommentPopoverIsShown,
                            "Return must close an existing comment editor")
                        @MainActor func waitForEditedComment(_ editRemaining:Int) {
                            guard editRemaining>0 else{fail("Edited comment body did not reach the model")}
                            if controller.debugComments.first?.comment.body==editedBody,
                               controller.preview.lastRevision==document.revision,
                               web.debugCount(".markato-comment-bubble.is-selected")==0,
                               web.debugCount(".markato-comment-highlight.is-selected")==0,
                               !controller.source.debugHasSelectedCommentRange {
                                guard let edited=controller.debugComments.first else{fail("Edited comment disappeared")}
                                let serialized=MarkdownComments.serialize(edited.comment,newline:document.newline)
                                check(serialized.hasSuffix(" | "+MarkdownComments.marker+" -->") &&
                                      document.source.string.contains(serialized),
                                    "Popover editing must replace the compact v3 record in place")
                                let reparsed=MarkdownComments.records(in:document.source.string)
                                check(reparsed.count==1 && reparsed[0].comment.body==editedBody,
                                    "Edited compact v3 record must remain independently parseable")
                                let anchorEdit=(document.source.string as NSString).range(of:"editor")
                                check(anchorEdit.location != NSNotFound &&
                                      anchorEdit.location<(controller.debugComments.first?.recordRange.location ?? 0),
                                    "Could not locate text inside the live comment anchor")
                                controller.source.textView.setSelectedRange(anchorEdit)
                                insertAfterCommentCommand("writer",range:anchorEdit,in:controller,document:document)
                                func anchorAndRecordAreSynchronized(prefix:String?=nil)->Bool {
                                    guard let value=controller.debugComments.first,
                                          let range=value.anchorRange else{return false}
                                    let anchorText=(document.source.string as NSString).substring(with:range)
                                    let record=MarkdownComments.serialize(value.comment,newline:document.newline)
                                    return anchorText==value.comment.anchor.exact &&
                                        (prefix.map{anchorText.hasPrefix($0)} ?? true) &&
                                        document.source.string.contains(record) &&
                                        controller.source.textView.string==document.source.string
                                }
                                @MainActor func waitForUpdatedAnchor(_ anchorRemaining:Int) {
                                    guard anchorRemaining>0 else{fail("The adjacent quoted selector did not follow its edited text")}
                                    if controller.debugComments.first?.comment.id==id,
                                       controller.debugComments.first?.comment.anchor.exact.contains("writer") == true,
                                       anchorAndRecordAreSynchronized() {
                                        guard let start=controller.debugComments.first?.anchorRange?.location else {
                                            fail("Updated comment lost its source anchor")
                                        }
                                        controller.source.textView.setSelectedRange(NSRange(location:start,length:0))
                                        insertAfterCommentCommand("New ",range:NSRange(location:start,length:0),in:controller,document:document)
                                        waitForFirstPrefix(500);return
                                    }
                                    DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                                        waitForUpdatedAnchor(anchorRemaining-1)
                                    }
                                }
                                @MainActor func waitForFirstPrefix(_ prefixRemaining:Int) {
                                    guard prefixRemaining>0 else{fail("Text typed at the anchor start was not added to the comment")}
                                    if anchorAndRecordAreSynchronized(prefix:"New "),
                                       let start=controller.debugComments.first?.anchorRange?.location {
                                        // A second native transaction catches model/source
                                        // divergence left by a rewrite inside the first one.
                                        controller.source.textView.setSelectedRange(NSRange(location:start,length:0))
                                        insertAfterCommentCommand("A",range:NSRange(location:start,length:0),in:controller,document:document)
                                        waitForSecondPrefix(500);return
                                    }
                                    DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                                        waitForFirstPrefix(prefixRemaining-1)
                                    }
                                }
                                @MainActor func waitForSecondPrefix(_ prefixRemaining:Int) {
                                    guard prefixRemaining>0 else{fail("Repeated anchor-start typing did not remain synchronized")}
                                    if anchorAndRecordAreSynchronized(prefix:"ANew ") {
                                        controller.sidebar.debugOpenSelectedComment();waitForReopenedComment(500);return
                                    }
                                    DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                                        waitForSecondPrefix(prefixRemaining-1)
                                    }
                                }
                                @MainActor func waitForReopenedComment(_ reopenRemaining:Int) {
                                    guard reopenRemaining>0 else{fail("Edited comment could not be reopened")}
                                    if controller.debugCommentPopoverIsShown {
                                        check(controller.debugCommentPopoverText==editedBody,
                                            "Reopened comment editor must show the saved body")
                                        controller.source.debugBeginSourceClick()
                                        check(!controller.debugCommentPopoverIsShown,
                                            "Clicking the source editor must close the comment popup")
                                        check(!controller.source.debugHasSelectedCommentRange,
                                            "Clicking the source editor must clear the selected comment")
                                        @MainActor func waitForBubble(_ bubbleRemaining:Int) {
                                            guard bubbleRemaining>0 else {
                                                fail("Could not locate the comment bubble for tracking")
                                            }
                                            if web.debugCount(".markato-comment-bubble.is-selected")==0,
                                               let bubble=web.debugRect(".markato-comment-bubble") {
                                                controller.preview.openComment?(id,web,bubble)
                                                waitForTrackedPopover(500);return
                                            }
                                            DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                                                waitForBubble(bubbleRemaining-1)
                                            }
                                        }
                                        waitForBubble(500);return
                                    }
                                    DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                                        waitForReopenedComment(reopenRemaining-1)
                                    }
                                }
                                waitForUpdatedAnchor(500);return
                            }
                            DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                                waitForEditedComment(editRemaining-1)
                            }
                        }
                        waitForEditedComment(500);return
                    }
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForSidebarPopover(remaining-1)}
                }
                @MainActor func resolveComment() {
                    let output=URL(fileURLWithPath:"/private/tmp/markato-comments-integration.pdf")
                    try? FileManager.default.removeItem(at:output);document.debugExportPDF(to:output)
                    @MainActor func waitForPDF(_ remaining:Int) {
                        guard remaining>0 else{fail("Commented PDF export did not finish")}
                        if !document.isProducingOutput,let pdf=PDFDocument(url:output) {
                            let annotations=(0..<pdf.pageCount).flatMap{pdf.page(at:$0)?.annotations ?? []}
                            check(annotations.contains{$0.type?.lowercased().contains("highlight") == true},
                                "PDF export must contain a standard highlight annotation")
                            check(annotations.contains{$0.contents?.contains("Could we make this introduction") == true},
                                "PDF annotation must preserve the comment body")
                            try? FileManager.default.removeItem(at:output)
                            let selectionBeforeResolve=controller.source.selection
                            controller.debugToggleCommentResolved(id)
                            @MainActor func waitForResolution(_ resolveRemaining:Int) {
                                guard resolveRemaining>0 else{fail("Resolving a comment did not remove its inline record")}
                                if controller.debugComments.isEmpty &&
                                   !document.source.string.contains(MarkdownComments.marker) {
                                    document.undoManager?.undo()
                                    @MainActor func waitForUndo(_ undoRemaining:Int) {
                                        guard undoRemaining>0 else{fail("Resolved comment could not be restored with Undo: comments=\(controller.debugComments.count), marker=\(document.source.string.contains(MarkdownComments.marker)), revision=\(document.revision), undo=\(document.undoManager?.undoActionName ?? "none"), redo=\(document.undoManager?.redoActionName ?? "none")")}
                                        if controller.debugComments.count==1 &&
                                           document.source.string.contains(MarkdownComments.marker) {
                                            check(controller.source.selection==selectionBeforeResolve,
                                                "Undoing resolution moved the source selection: before=\(selectionBeforeResolve), after=\(controller.source.selection), undo=\(document.undoManager?.undoActionName ?? "none"), redo=\(document.undoManager?.redoActionName ?? "none"), level=\(document.undoManager?.groupingLevel ?? -1)")
                                            guard let restoredID=controller.debugComments.first?.comment.id else {
                                                fail("Undo restored a comment without an identity")
                                            }
                                            controller.debugOpenCommentPopover(restoredID)
                                            @MainActor func waitForDeletePopover(_ popupRemaining:Int) {
                                                guard popupRemaining>0 else{fail("Restored comment did not reopen for deletion")}
                                                guard controller.debugCommentPopoverIsShown else {
                                                    DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                                                        waitForDeletePopover(popupRemaining-1)
                                                    }
                                                    return
                                                }
                                                check(controller.debugDeleteCommentFromPopover(),
                                                    "Comment popover trash button was unavailable")
                                                @MainActor func waitForPopoverDeletion(_ deleteRemaining:Int) {
                                                    guard deleteRemaining>0 else{fail("Popover deletion did not remove the compact v3 record")}
                                                    if controller.debugComments.isEmpty &&
                                                       !document.source.string.contains(MarkdownComments.marker) {
                                                        document.undoManager?.undo()
                                                        @MainActor func waitForDeleteUndo(_ restoreRemaining:Int) {
                                                            guard restoreRemaining>0 else{fail("Popover deletion could not be undone")}
                                                            if controller.debugComments.count==1,
                                                               let restored=controller.debugComments.first,
                                                               document.source.string.contains(
                                                                MarkdownComments.serialize(restored.comment,newline:document.newline)) {
                                                                print("COMMENTS INTEGRATION PASSED: adjacent add/edit/storage, anchor highlighting, resolve and popover deletion, undo, and annotated PDF export")
                                                                fflush(nil);_exit(EXIT_SUCCESS)
                                                            }
                                                            DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                                                                waitForDeleteUndo(restoreRemaining-1)
                                                            }
                                                        }
                                                        waitForDeleteUndo(500);return
                                                    }
                                                    DispatchQueue.main.asyncAfter(deadline:.now()+0.01) {
                                                        waitForPopoverDeletion(deleteRemaining-1)
                                                    }
                                                }
                                                waitForPopoverDeletion(500)
                                            }
                                            waitForDeletePopover(500);return
                                        }
                                        DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForUndo(undoRemaining-1)}
                                    }
                                    waitForUndo(500);return
                                }
                                DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForResolution(resolveRemaining-1)}
                            }
                            waitForResolution(500);return
                        }
                        DispatchQueue.main.asyncAfter(deadline:.now()+0.02){waitForPDF(remaining-1)}
                    }
                    waitForPDF(500)
                }
                waitForSidebarPopover(500);return
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.01){waitForComment(remaining-1)}
        }
        waitForComment(500)
    }
    private static func verifyMermaid(_ controller:EditorWindowController,document:MarkdownDocument) {
        let preview=controller.preview
        let fixture=URL(fileURLWithPath:#filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Tests/fixtures/mermaid/native.md")
        guard let text=try? String(contentsOf:fixture,encoding:.utf8) else{fail("Missing Mermaid native fixture")}
        document.setInitialText(text)
        func wait(_ remaining:Int,_ images:Int,_ errors:Int,_ completion:@escaping()->Void) {
            guard remaining>0 else{fail("Mermaid native preview did not settle: \(preview.debugGeometry())")}
            let web=preview.previewView
            if preview.lastRevision==document.revision,
               web.debugCount(".mermaid-diagram img")==images,web.debugCount(".mermaid-error")==errors,
               (web.debugRect(".mermaid-diagram img")?.height ?? 0)>0 {
                completion()
            } else {DispatchQueue.main.asyncAfter(deadline:.now()+0.02){wait(remaining-1,images,errors,completion)}}
        }
        wait(500,3,1) {
            let web=preview.previewView
            check(web.debugCount(".katex")>0,"Mermaid must coexist with KaTeX in Ultralight")
            check(web.debugText.contains("surrounding paragraph survives"),"Mermaid errors must preserve neighboring Markdown")
            check(web.debugCount("svg")==0,"Diagram SVGs must be isolated in images")
            let before=capture(web)
            check(before.inkRows.filter{$0>10}.count>30,"Mermaid preview must paint content")
            try? before.png.write(to:URL(fileURLWithPath:"/private/tmp/markato-mermaid-native.png"))
            guard let window=controller.window,let original=web.debugRect(".mermaid-diagram img") else {
                fail("Missing Mermaid window/image geometry")
            }
            let diagram=capture(web,rect:original)
            check(diagram.inkRows.filter{$0>5}.count>8,"The SVG image itself must paint nodes, labels and arrows")
            let size=window.contentLayoutRect.size
            window.setContentSize(NSSize(width:700,height:size.height))
            wait(500,3,1) {
                guard let resized=preview.previewView.debugRect(".mermaid-diagram img") else{fail("Missing resized Mermaid image")}
                check(resized.width<=preview.previewView.bounds.width,"Mermaid must fit the preview width")
                check(abs(original.width/original.height-resized.width/resized.height)<0.02,
                    "Mermaid resize must preserve aspect ratio")
                let range=(text as NSString).range(of:"unknownDiagram")
                document.replace(range,with:"flowchart LR")
                wait(500,4,0) {
                    check(preview.previewView.debugText.contains("surrounding paragraph survives"),
                        "Editing Mermaid must preserve the surrounding preview")
                    document.undoManager?.undo()
                    wait(500,3,1) {
                        document.undoManager?.redo()
                        wait(500,4,0) {
                            print("MERMAID INTEGRATION PASSED: SVG image painting, repeated diagrams, math, resize, edit, undo and redo")
                            fflush(nil);_exit(EXIT_SUCCESS)
                        }
                    }
                }
            }
        }
    }
    private static func verifyLinks(_ controller:EditorWindowController,document:MarkdownDocument) {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        let legal=directory.appendingPathComponent("LEGAL.md")
        let padding=String(repeating:"A paragraph to scroll past.\n\n",count:180)
        let text="""
        <p align="center">
          <a href="#download">Download</a> · <a href="missing.md">Broken</a>
          <img src=".github/readme/recipe.png" width="48" alt="Recipe">
        </p>

        \(padding)
        ## Download

        <a href="LEGAL.md#privacy-notice">Privacy</a> · <a href="#download">Again</a>

        \(padding)
        """
        do {
            let folder=directory.appendingPathComponent(".github/readme")
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            let bitmap=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:32,pixelsHigh:32,bitsPerSample:8,
                samplesPerPixel:3,hasAlpha:false,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
            memset(bitmap.bitmapData!,0,bitmap.bytesPerRow*bitmap.pixelsHigh)
            try bitmap.representation(using:.png,properties:[:])!.write(to:folder.appendingPathComponent("recipe.png"))
            try (padding+"## Privacy Notice\n\n"+padding).write(to:legal,atomically:true,encoding:.utf8)
            let file=directory.appendingPathComponent("README.md")
            try text.write(to:file,atomically:true,encoding:.utf8)
            document.fileURL=file
            document.setInitialText(text)
        } catch {fail(error.localizedDescription)}
        let preview=controller.preview,web=preview.previewView
        Task { @MainActor in
            @MainActor func wait(_ label:String,_ ready:()->Bool) async {
                for _ in 0..<500 {
                    if ready() {return}
                    try? await Task.sleep(for:.milliseconds(10))
                }
                fail("Timed out waiting for \(label), hover=\(web.debugAnnotation ?? "-"), \(preview.debugGeometry())")
            }
            @MainActor func point(_ title:String)->NSPoint {
                guard let rect=web.debugRect("a",containing:title) else{fail("Missing link \(title)")}
                return NSPoint(x:rect.midX,y:rect.midY+web.paintedOffsetY)
            }
            @MainActor func event(_ type:NSEvent.EventType,_ point:NSPoint)->NSEvent {
                guard let window=web.window,let event=NSEvent.mouseEvent(with:type,
                    location:web.convert(point,to:nil),modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,
                    windowNumber:window.windowNumber,context:nil,eventNumber:1,clickCount:type == .mouseMoved ? 0:1,pressure:0)
                    else{fail("Missing window")}
                return event
            }
            @MainActor func motion(_ point:NSPoint) {web.mouseMoved(with:event(.mouseMoved,point))}
            @MainActor func activate(_ point:NSPoint) {
                web.mouseDown(with:event(.leftMouseDown,point))
                web.mouseUp(with:event(.leftMouseUp,point))
            }
            await wait("local image pixels") {
                guard preview.lastRevision==document.revision,!preview.hasPendingPresentation,
                      let rect=web.debugRect("img"),rect.width==48,rect.height==48 else{return false}
                return capture(web,rect:rect).inkRows.filter{$0>5}.count>35
            }
            motion(point("Broken"))
            await wait("missing link annotation") {web.debugAnnotation?.contains("File not found")==true}
            motion(point("Download"))
            await wait("heading annotation") {web.debugAnnotation?.contains("Jump to Download")==true}
            activate(point("Download"))
            await wait("same-document jump") {
                guard let y=preview.debugHeadingViewportY(containing:"Download") else{return false}
                return y>=0 && y<preview.bounds.height && !preview.hasPendingPresentation
            }
            let privacy=point("Privacy")
            motion(privacy)
            await wait("file annotation") {web.debugAnnotation?.contains("LEGAL.md")==true}
            for step in 0..<12 {
                motion(NSPoint(x:privacy.x+CGFloat(step%3),y:privacy.y))
                try? await Task.sleep(for:.milliseconds(25))
                check(web.debugAnnotation?.contains("LEGAL.md")==true,"Moving within the link hid the annotation")
            }
            activate(privacy)
            await wait("other document jump") {
                guard let doc=NSDocumentController.shared.document(for:legal),
                      let other=doc.windowControllers.first as? EditorWindowController,
                      let y=other.preview.debugHeadingViewportY(containing:"Privacy Notice") else{return false}
                return y>=0 && y<other.preview.bounds.height
            }
            check(web.debugRect("a",containing:"Privacy") != nil,"Opening a second window replaced the original DOM")
            NSDocumentController.shared.document(for:legal)?.close()
            controller.window?.makeKeyAndOrderFront(nil)
            await wait("second document close") {NSDocumentController.shared.document(for:legal)==nil}
            motion(privacy)
            await wait("file annotation after close") {web.debugAnnotation?.contains("LEGAL.md")==true}
            activate(privacy)
            await wait("reopen linked document") {NSDocumentController.shared.document(for:legal) != nil}
            try? FileManager.default.removeItem(at:directory)
            print("LINK INTEGRATION PASSED");fflush(nil);_exit(EXIT_SUCCESS)
        }
    }
    private static func verifyHorizontalWheel(_ controller:EditorWindowController,document:MarkdownDocument) {
        let preview=controller.preview,web=preview.previewView
        let text=["first","second"].map { label in
            "```swift\nlet value = \"\(label)\(String(repeating:"0123456789",count:40))\"\n```"
        }.joined(separator:"\n\n")
        document.setInitialText(text)
        func wait(_ remaining:Int,_ ready:@escaping()->Bool,_ completion:@escaping()->Void) {
            guard remaining>0 else{fail("Horizontal wheel check timed out")}
            if ready() {completion()}
            else {DispatchQueue.main.asyncAfter(deadline:.now()+0.01){wait(remaining-1,ready,completion)}}
        }
        func left(_ label:String)->CGFloat {
            guard let span=web.debugRect("code .syntax-string",containing:label) else{fail("Missing code span")}
            return span.minX
        }
        wait(500,{preview.lastRevision==document.revision && !preview.hasPendingPresentation}) {
            guard let first=web.debugRect("pre",containing:"first"),
                  let second=web.debugRect("pre",containing:"second") else{fail("Missing wide code blocks")}
            let a=NSPoint(x:first.midX,y:first.midY),b=NSPoint(x:second.midX,y:second.midY)
            let x=left("first"),y=left("second"),origin=preview.clipOrigin
            let initial=capture(web,rect:first).bytes
            let line=controller.source.verticalLineScroll
            web.debugHorizontalWheel(-1,precise:false,at:a)
            wait(200,{web.debugHorizontalBatches>=1}) {
                check(abs(x-left("first")-line)<1,"Horizontal line moved \(x-left("first")), expected \(line)")
                check(web.debugHorizontalPaints==1 && capture(web,rect:first).bytes != initial,
                    "Horizontal scroll did not update the displayed pixels")
                for _ in 0..<40 {web.debugHorizontalWheel(-0.25,precise:true,at:a)}
                web.debugHorizontalWheel(-20,precise:true,at:b)
                wait(200,{web.debugHorizontalBatches>=3}) {
                    check(web.debugHorizontalBatches==3 && abs(x-left("first")-line-10)<1 &&
                        abs(y-left("second")-20)<1,"Lost or misdirected horizontal wheel input")
                    web.debugHorizontalWheel(200,precise:true,at:a)
                    web.debugHorizontalWheel(-4,precise:true,at:a)
                    wait(200,{web.debugHorizontalBatches>=5}) {
                        check(abs(x-left("first")-4)<1 && preview.clipOrigin==origin,
                            "Reversal at the left edge moved the wrong distance or scrolled the document")
                        let paints=web.debugHorizontalPaints
                        web.debugHorizontalWheel(4,precise:true,at:a)
                        wait(200,{web.debugHorizontalBatches>=6}) {
                            check(abs(x-left("first"))<1 && web.debugHorizontalPaints==paints+1,
                                "Returning to the left edge did not repaint")
                            web.debugHorizontalWheel(4,precise:true,at:a)
                            wait(200,{web.debugHorizontalBatches>=7}) {
                                check(web.debugHorizontalPaints==paints+1,"Copied the bitmap at a stationary edge")
                                print("HORIZONTAL WHEEL PASSED: line distance, pixels, fractional burst, separate targets, reversal and stationary edge")
                                fflush(nil);_exit(EXIT_SUCCESS)
                            }
                        }
                    }
                }
            }
        }
    }

    private static func verifyHighlighting(_ controller:EditorWindowController,document:MarkdownDocument) {
        let preview=controller.preview
        let fixture=URL(fileURLWithPath:#filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Tests/fixtures/highlighting/native.md")
        guard let text=try? String(contentsOf:fixture,encoding:.utf8) else{fail("Missing highlighting native fixture")}
        document.setInitialText(text)
        func wait(_ remaining:Int,_ label:String,_ completion:@escaping()->Void) {
            guard remaining>0 else{fail("Code highlighting preview did not settle: \(preview.debugGeometry())")}
            let web=preview.previewView
            if preview.lastRevision==document.revision,web.debugText.contains(label),
               web.debugCount("code .syntax-string")>0 {
                completion()
            } else {DispatchQueue.main.asyncAfter(deadline:.now()+0.02){wait(remaining-1,label,completion)}}
        }
        wait(500,"NATIVE_HIGHLIGHT_STRING") {
            let web=preview.previewView
            check(web.debugCount("code.language-swift .syntax-string")>0 &&
                  web.debugCount("code.language-typst .syntax-string")>0,
                "Extended Swift and Typst grammars must render token spans")
            check(web.debugText.contains("NATIVE_SWIFT_STRING") && web.debugText.contains("NATIVE_TYPST_STRING"),
                "Extended languages must preserve literal source")
            check(web.debugCount("code.language-unknown-language span")==0,"Unknown languages must stay plain text")
            check(web.debugText.contains("<script>NATIVE_LITERAL_HTML</script>"),"Source HTML must remain literal code")
            check(web.debugCount("script")==0,"Code must never create executable elements")
            check(web.debugCount(".mermaid-diagram img")==1 && web.debugCount(".katex")>0,
                "Highlighting must coexist with math and Mermaid")
            guard let rect=web.debugRect("pre",containing:"NATIVE_HIGHLIGHT_STRING"),
                  let rep=web.bitmapImageRepForCachingDisplay(in:rect) else{fail("Missing highlighted code geometry")}
            web.cacheDisplay(in:rect,to:rep)
            let backgroundX=max(0,rep.pixelsWide-20),backgroundY=rep.pixelsHigh/2
            guard let background=rep.colorAt(x:backgroundX,y:backgroundY)?.usingColorSpace(.deviceRGB) else {
                fail("Missing highlighted code background pixel")
            }
            check(max(background.redComponent,background.greenComponent,background.blueComponent)<0.99,
                "Highlighted code block must paint its muted background")
            var colored=0
            for y in stride(from:0,to:rep.pixelsHigh,by:2) {
                for x in stride(from:0,to:rep.pixelsWide,by:2) {
                    guard let color=rep.colorAt(x:x,y:y)?.usingColorSpace(.deviceRGB) else{continue}
                    let components=[color.redComponent,color.greenComponent,color.blueComponent]
                    if (components.max() ?? 0)-(components.min() ?? 0)>0.15 {colored += 1}
                }
            }
            check(colored>20,"Highlighted code must paint colored token pixels")
            try? capture(web).png.write(to:URL(fileURLWithPath:"/private/tmp/markato-highlighting-native.png"))
            guard let window=controller.window else{fail("Missing highlighting window")}
            window.setContentSize(NSSize(width:700,height:window.contentLayoutRect.height))
            wait(500,"NATIVE_HIGHLIGHT_STRING") {
                check(preview.previewView.debugText.contains("NATIVE_HIGHLIGHT_COMMENT"),"Resize must preserve code text")
                let range=(text as NSString).range(of:"NATIVE_HIGHLIGHT_STRING")
                document.replace(range,with:"CHANGED_HIGHLIGHT_STRING")
                wait(500,"CHANGED_HIGHLIGHT_STRING") {
                    document.undoManager?.undo()
                    wait(500,"NATIVE_HIGHLIGHT_STRING") {
                        document.undoManager?.redo()
                        wait(500,"CHANGED_HIGHLIGHT_STRING") {
                            print("HIGHLIGHT INTEGRATION PASSED: token colors, literal code, math, Mermaid, resize, edit, undo and redo")
                            fflush(nil);_exit(EXIT_SUCCESS)
                        }
                    }
                }
            }
        }
    }
    private static func verifyUltralightPreview(_ controller:EditorWindowController,document:MarkdownDocument) {
        let preview=controller.preview
        func wait(_ remaining:Int,_ ready:@escaping()->Bool,_ failure:String,_ completion:@escaping()->Void) {
            guard remaining>0 else {
                fail("\(failure): \(preview.debugGeometry()), images=\(preview.previewView.debugCount("img")), " +
                    "delayedImages=\(preview.previewView.debugCount("img[data-astra-delayed-src]")), " +
                    "imageRect=\(String(describing:preview.previewView.debugRect("img")))")
            }
            if ready() {completion()}
            else {DispatchQueue.main.asyncAfter(deadline:.now()+0.01){wait(remaining-1,ready,failure,completion)}}
        }
        wait(500,{controller.hasPreparedViewport && preview.lastRevision==document.revision &&
            preview.previewView.debugText.contains("Markato")},"Ultralight did not publish the first viewport") {
            check(abs(controller.source.canvas.frame.width-controller.source.scroll.contentSize.width)<0.1,
                "Initial source width did not follow the clip after its vertical scroller appeared")
            check(preview.coversSourceViewport,"The first Ultralight window must cover the source viewport")
            check(preview.preparedFragmentCount>0,"The first Ultralight presentation must contain semantic blocks")
            check(preview.previewView.debugCount("section[data-id]")==preview.preparedFragmentCount,
                "Ultralight DOM and retained presentation must contain the same blocks")
            let firstHeading=preview.previewView.debugRect("h1",containing:"Markato")
            check(firstHeading != nil && abs((firstHeading?.minY ?? 0)-32)<1,
                "The first heading must begin at the document padding without inter-section spacing")
            check(preview.previewView.debugCount(".katex")>0,"Ultralight must retain Comrak's KaTeX output")
            check(preview.previewView.debugCount("tbody tr")>0,"Ultralight must render complete table markup")
            wait(1500,{preview.previewView.debugCount("img[data-astra-delayed-src]")==0 &&
                preview.previewView.debugCount("img")>0 && (preview.previewView.debugRect("img")?.height ?? 0)>100},
                "Ultralight did not resolve and lay out the bundled local image") {
                let startupCount=preview.preparedFragmentCount
                verifyPresentationFailureRecovery(controller,wait:wait) {
                    verifyTopResizeAnchor(controller,wait:wait) {
                        verifyMiddleResizeAnchor(controller,document:document,wait:wait) {
                            verifyPreviewSideScrolling(controller,document:document,wait:wait) {
                                verifyClickEditAlignment(controller,document:document,wait:wait) {
                                    continueAfterTopResize(controller,document:document,startupCount:startupCount,wait:wait)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    private static func verifyPreviewRewrap(_ controller:EditorWindowController,document:MarkdownDocument) {
        guard let window=controller.window else{fail("Missing preview rewrap window")}
        let preview=controller.preview
        func wait(_ remaining:Int,_ ready:@escaping()->Bool,_ failure:String,_ completion:@escaping()->Void) {
            guard remaining>0 else{fail("\(failure): \(preview.debugGeometry())")}
            if ready() {completion()}
            else {DispatchQueue.main.asyncAfter(deadline:.now()+0.01){wait(remaining-1,ready,failure,completion)}}
        }
        wait(800,{preview.lastRevision==document.revision &&
            preview.previewView.debugRect("p",containing:"This document is here") != nil},
            "Preview paragraph did not become ready") {
            let heading="An aligned calculation"
            let source=document.source.string as NSString
            let section35=source.range(of:"## Section 35 —")
            let formulaSearch=section35.location==NSNotFound ? NSRange(location:0,length:0):
                NSRange(location:section35.location,length:source.length-section35.location)
            let marker=source.range(of:"a(t) &= a",options:[],range:formulaSearch).location
            guard marker != NSNotFound else{fail("Missing formula resize fixture")}
            guard let formulaBlockID=controller.debugBlockID(at:marker) else {
                fail("Missing formula block identity")
            }
            let formulaSelector="section[data-id='\(formulaBlockID)'] .katex-display"
            var scrollSettled=false
            preview.previewView.debugScrollSettled={_ in scrollSettled=true}
            // Put a stable rendered landmark just inside the top edge. This
            // catches top-viewport motion directly rather than observing a
            // convenient element in the middle of the pane.
            controller.source.debugAlignViewport(at:marker,viewportY:96)
            preview.moveViewport()
            wait(800,{preview.lastRevision==document.revision && preview.coversSourceViewport &&
                preview.debugScrollMapError.map{abs($0)<0.01}==true &&
                (scrollSettled || !preview.hasPendingPresentation) &&
                preview.debugHeadingViewportY(containing:heading) != nil},
                "Middle preview did not settle before continuous resize") {
            preview.previewView.debugScrollSettled=nil
            guard let formula=preview.debugElementViewportRect(formulaSelector) else {
                fail("Missing display formula before window resize")
            }
            guard formula.minY < 100, formula.maxY > 0 else {
                fail("Resize formula is not crossing the preview top region: rect=\(formula)")
            }
            let formulaY=formula.minY
            let reflowParagraph="This is passage 35"
            guard let before=preview.previewView.debugRect("p",containing:reflowParagraph) else {
                fail("Missing preview paragraph before resize")
            }
            let startSize=window.contentLayoutRect.size
            // Cross a real line break even when the passage still fits
            // its original line count after a 95-point pane contraction.
            let targetSize=NSSize(width:max(window.minSize.width,startSize.width-340),height:startSize.height)
            let steps=72
            var step=0,commitsDuringMotion=0,drawsOfCommittedFrames=0,awaitingCommittedDraw=false
            var heightsDuringMotion=[CGFloat]()
            let sourceResizeAnchor=controller.source.debugRenderedViewportAnchor
            guard let sourceResizeY=controller.source.debugRenderedViewportY(for:sourceResizeAnchor) else {
                fail("Missing continuous-resize source anchor")
            }
            let probeRect=NSRect(x:0,y:0,width:min(240,preview.bounds.width),height:min(120,preview.bounds.height))
            let stablePixels=capture(preview,rect:probeRect)
            var domAnchorErrors=[CGFloat]()
            var formulaAnchorErrors=[CGFloat]()
            var bitmapAlignmentErrors=[CGFloat]()
            var sourceAnchorYs=[CGFloat]()
            var visualShifts=[Int?]()
            var preReleasePixels:PixelCapture?
            var preReleaseDOMY:CGFloat?
            var preReleaseSourceY:CGFloat?
            preview.debugPresentationCommitted={
                commitsDuringMotion += 1
                awaitingCommittedDraw=true
                if let y=preview.debugDOMResizeAnchorViewportY,
                   let target=preview.debugDOMResizeAnchorTargetViewportY {
                    domAnchorErrors.append(abs(y-target))
                }
                if let rect=preview.debugElementViewportRect(formulaSelector) {
                    formulaAnchorErrors.append(abs(rect.minY-formulaY))
                }
                bitmapAlignmentErrors.append(preview.debugBitmapAlignmentError)
                if let height=preview.previewView.debugRect("p",containing:reflowParagraph)?.height {
                    heightsDuringMotion.append(height)
                }
            }
            preview.previewView.debugDidDraw={
                if awaitingCommittedDraw {drawsOfCommittedFrames += 1;awaitingCommittedDraw=false}
            }
            guard let gestureWindow=controller.split.window else{fail("Missing resize gesture window")}
            let downPoint=NSPoint(x:gestureWindow.contentLayoutRect.midX,y:gestureWindow.contentLayoutRect.midY)
            guard let down=NSEvent.mouseEvent(with:.leftMouseDown,location:downPoint,
                modifierFlags:[],timestamp:0,windowNumber:gestureWindow.windowNumber,
                context:nil,eventNumber:1,clickCount:1,pressure:1) else {
                fail("Could not create divider mouse-down")
            }
            let timer=Timer(timeInterval:1.0/60.0,repeats:true) {timer in
                MainActor.assumeIsolated {
                    if step>0 {
                        controller.split.layoutSubtreeIfNeeded();window.displayIfNeeded()
                        visualShifts.append(visualVerticalShift(stablePixels,
                            capture(preview,rect:probeRect),maxShift:80))
                        if let y=controller.source.debugRenderedViewportY(for:sourceResizeAnchor) {
                            sourceAnchorYs.append(y)
                        }
                    }
                    guard step<steps else {
                        preReleasePixels=capture(preview,rect:probeRect)
                        preReleaseDOMY=preview.debugDOMResizeAnchorViewportY
                        preReleaseSourceY=controller.source.debugRenderedViewportY(for:sourceResizeAnchor)
                        guard let up=NSEvent.mouseEvent(with:.leftMouseUp,
                            location:NSPoint(x:downPoint.x+targetSize.width-startSize.width,y:downPoint.y),
                            modifierFlags:[],timestamp:Double(step+1)/60,
                            windowNumber:gestureWindow.windowNumber,context:nil,eventNumber:step+2,
                            clickCount:1,pressure:0) else{fail("Could not create divider mouse-up")}
                        NSApp.postEvent(up,atStart:false);timer.invalidate();return
                    }
                    step += 1
                    let fraction=CGFloat(step)/CGFloat(steps)
                    guard let drag=NSEvent.mouseEvent(with:.leftMouseDragged,
                        location:NSPoint(x:downPoint.x+(targetSize.width-startSize.width)*fraction,y:downPoint.y),
                        modifierFlags:[],timestamp:Double(step)/60,
                        windowNumber:gestureWindow.windowNumber,context:nil,eventNumber:step+1,
                        clickCount:1,pressure:1) else{fail("Could not create divider drag")}
                    NSApp.postEvent(drag,atStart:false)
                }
            }
            RunLoop.main.add(timer,forMode:.common)
            let gesture=WindowResizeGestureTarget(window:gestureWindow,
                begin:{controller.windowWillStartLiveResize(Notification(
                    name:NSWindow.willStartLiveResizeNotification,object:gestureWindow))},
                end:{controller.windowDidEndLiveResize(Notification(
                    name:NSWindow.didEndLiveResizeNotification,object:gestureWindow))})
            gesture.mouseDown(with:down)
            timer.invalidate()
            window.contentView?.layoutSubtreeIfNeeded();window.displayIfNeeded()
            let immediateReleasePixels=capture(preview,rect:probeRect)
            let immediateReleaseDOMY=preview.debugDOMResizeAnchorViewportY
            let immediateReleaseSourceY=controller.source.debugRenderedViewportY(for:sourceResizeAnchor)
            preview.debugPresentationCommitted=nil;preview.previewView.debugDidDraw=nil
            guard step==steps,commitsDuringMotion>=6,drawsOfCommittedFrames>=6,
                  heightsDuringMotion.contains(where:{$0>before.height+10}),
                  sourceAnchorYs.count==steps,
                  sourceAnchorYs.allSatisfy({$0==sourceResizeY}),
                  domAnchorErrors.count==commitsDuringMotion,
                  domAnchorErrors.allSatisfy({$0<1}),
                  formulaAnchorErrors.count==commitsDuringMotion,
                  formulaAnchorErrors.allSatisfy({$0<1}),
                  bitmapAlignmentErrors.count==commitsDuringMotion,
                  bitmapAlignmentErrors.allSatisfy({$0==0}),
                  visualShifts.count==steps,
                  let preReleasePixels,
                  preReleaseSourceY==immediateReleaseSourceY,
                  visualVerticalShift(preReleasePixels,immediateReleasePixels,maxShift:40)==0 else {
                fail("Preview did not keep the same rendered characters stationary during the native window-resize gesture and mouse-up: before=\(before), formula=\(formula), sourceY=\(sourceResizeY), sourceYs=\(sourceAnchorYs), steps=\(step), commits=\(commitsDuringMotion), committedDraws=\(drawsOfCommittedFrames), heights=\(heightsDuringMotion), domAnchorErrors=\(domAnchorErrors), formulaAnchorErrors=\(formulaAnchorErrors), preReleaseDOM=\(String(describing:preReleaseDOMY)), immediateReleaseDOM=\(String(describing:immediateReleaseDOMY)), preReleaseSource=\(String(describing:preReleaseSourceY)), immediateReleaseSource=\(String(describing:immediateReleaseSourceY)), bitmapAlignmentErrors=\(bitmapAlignmentErrors), visualShifts=\(visualShifts), releasePixelShift=\(String(describing:preReleasePixels.map{visualVerticalShift($0,immediateReleasePixels,maxShift:40)})), \(preview.debugGeometry())")
            }
            let deadline=Date(timeIntervalSinceNow:2)
            while Date()<deadline {
                if abs((preview.previewView.geometry()?.width ?? 0)-preview.bounds.width)<1,
                   (preview.previewView.debugRect("p",containing:reflowParagraph)?.height ?? 0)>before.height+10 {
                    break
                }
                _=RunLoop.current.run(mode:.eventTracking,before:Date(timeIntervalSinceNow:0.01))
            }
            guard abs((preview.previewView.geometry()?.width ?? 0)-preview.bounds.width)<1,
                  let after=preview.previewView.debugRect("p",containing:reflowParagraph),
                  after.height>before.height+10 else {
                fail("Preview paragraph did not settle after uninterrupted tracking: before=\(before), after=\(String(describing:preview.previewView.debugRect("p",containing:reflowParagraph))), bounds=\(preview.bounds.width), web=\(preview.previewView.geometry()?.width ?? -1), \(preview.debugGeometry())")
            }
            let releaseOrigin=preview.clipOrigin
            let releaseDOMY=preview.debugDOMResizeAnchorViewportY
            let releaseFormulaY=preview.debugElementViewportRect(formulaSelector)?.minY
            let releaseFrame=preview.committedFrameID
            wait(800,{preview.lastRevision==document.revision && !preview.displaysCompleteDocument &&
                !preview.isRenderingPresentation &&
                abs((preview.previewView.geometry()?.width ?? 0)-preview.bounds.width)<1},
                "Final-width bounded presentation did not settle after mouse-up") {
                window.contentView?.layoutSubtreeIfNeeded();window.displayIfNeeded()
                let afterDOMY=preview.debugDOMResizeAnchorViewportY
                check(afterDOMY.flatMap { y in preview.debugDOMResizeAnchorTargetViewportY.map{abs(y-$0)<1} }==true,
                    "Mouse-up moved the top preview character: originBefore=\(releaseOrigin), originAfter=\(preview.clipOrigin), characterBefore=\(String(describing:releaseDOMY)), characterAfter=\(String(describing:afterDOMY)), target=\(String(describing:preview.debugDOMResizeAnchorTargetViewportY)), \(preview.debugGeometry())")
                check(releaseFormulaY.flatMap { before in
                    preview.debugElementViewportRect(formulaSelector).map { abs($0.minY-before)<1 }
                }==true,"Mouse-up moved the visible display formula")
                check(controller.source.debugRenderedViewportY(for:sourceResizeAnchor)==sourceResizeY,
                    "Mouse-up or completed background geometry moved visible source content")
                check(preview.debugBitmapAlignmentError==0,
                    "Final-width bounded publication left a bitmap alignment residual")
                DispatchQueue.main.asyncAfter(deadline:.now()+0.2) {
                    window.contentView?.layoutSubtreeIfNeeded();window.displayIfNeeded()
                    check(preview.committedFrameID==releaseFrame,
                        "Background measurement published an unrelated post-release frame")
                    check(preview.debugDOMResizeAnchorViewportY.flatMap { y in
                        preview.debugDOMResizeAnchorTargetViewportY.map{abs(y-$0)<1}
                    }==true,
                        "A queued post-release callback moved the top preview character")
                    check(controller.source.debugRenderedViewportY(for:sourceResizeAnchor)==sourceResizeY,
                        "A queued post-release callback moved visible source content")
                    controller.source.debugScrollViewport(by:80)
                    wait(300,{preview.clipOrigin != releaseOrigin &&
                        preview.debugScrollMapError.map{abs($0)<0.01}==true},
                        "The next source movement did not release resize anchoring and resume reading alignment") {
                        print("PREVIEW REWRAP PASSED: native 60 Hz window-resize motion produced \(commitsDuringMotion) coherent commits and \(drawsOfCommittedFrames) draws; the source stayed exact, the visible formula stayed within subpixel scroll quantization, and mouse-up caused zero pixel displacement")
                        fflush(stdout);_exit(EXIT_SUCCESS)
                    }
                }
            }
            }
        }
    }
    private static func verifyPreviewScrollbar(_ controller:EditorWindowController,document:MarkdownDocument) {
        let preview=controller.preview,source=controller.source
        func wait(_ remaining:Int,_ ready:@escaping()->Bool,_ completion:@escaping()->Void) {
            guard remaining>0 else{fail("Preview scrollbar did not settle: \(preview.debugGeometry())")}
            if ready() {completion()}
            else {DispatchQueue.main.asyncAfter(deadline:.now()+0.01){wait(remaining-1,ready,completion)}}
        }
        func verifyGlobalMetrics() {
            let total=preview.debugPreviewHeight,end=max(1,total-preview.bounds.height)
            check(abs(preview.debugScrollbarValue-Double(preview.clipOrigin/end))<0.00001,
                "Preview scrollbar position uses fragment-local coordinates")
            check(abs(preview.debugScrollbarProportion-preview.bounds.height/total)<0.00001,
                "Preview scrollbar size uses fragment-local height")
        }
        wait(3000,{controller.hasMeasuredPreviewDocument && !preview.hasPendingPresentation}) {
            let initialRange=preview.displayedSourceRange
            var previous=preview.debugScrollbarValue
            @MainActor func sourceStep(_ index:Int) {
                if index==35 {
                    check(preview.displayedSourceRange != initialRange,"Scrollbar test never replaced the mounted window")
                    knobStep(0,sourceOrigin:source.viewportOrigin);return
                }
                source.debugScrollViewport(by:400)
                wait(800,{!preview.hasPendingPresentation && preview.coversSourceViewport &&
                    preview.debugScrollMapError.map{abs($0)<0.01}==true}) {
                    verifyGlobalMetrics()
                    check(preview.debugScrollbarValue+0.001>=previous,
                        "Preview scrollbar moved backward during downward editor scrolling: index=\(index), before=\(previous), after=\(preview.debugScrollbarValue), \(preview.debugGeometry())")
                    previous=preview.debugScrollbarValue
                    sourceStep(index+1)
                }
            }
            @MainActor func knobStep(_ index:Int,sourceOrigin:CGFloat) {
                let positions=[0.65,0.1,1.0,0.0]
                guard index<positions.count else {
                    print("PREVIEW SCROLLBAR INTEGRATION PASSED");fflush(nil);_exit(EXIT_SUCCESS)
                }
                preview.debugScrollKnob(to:positions[index])
                wait(1500,{!preview.hasPendingPresentation}) {
                    verifyGlobalMetrics()
                    check(abs(preview.debugScrollbarValue-positions[index])<0.005,
                        "Dragging the preview scrollbar did not reach the document destination")
                    check(abs(source.viewportOrigin-sourceOrigin)<0.01,"Preview scrollbar moved the editor")
                    check(!preview.displaysCompleteDocument,"Preview scrollbar mounted the entire document")
                    knobStep(index+1,sourceOrigin:sourceOrigin)
                }
            }
            sourceStep(0)
        }
    }

    private static func verifyPreviewWindowScrolling(_ controller:EditorWindowController,document:MarkdownDocument) {
        let preview=controller.preview,source=controller.source
        func wait(_ remaining:Int,_ ready:@escaping()->Bool,_ completion:@escaping()->Void) {
            guard remaining>0 else{fail("Preview scrolling did not settle: \(preview.debugGeometry())")}
            if ready() {completion()}
            else {DispatchQueue.main.asyncAfter(deadline:.now()+0.01){wait(remaining-1,ready,completion)}}
        }
        func settled()->Bool {
            let rect=preview.convert(preview.previewView.bounds,from:preview.previewView)
            // Scroll painting runs asynchronously even when no DOM window is
            // being replaced. Allow it to catch up before inspecting coverage.
            return !preview.hasPendingPresentation && rect.minY<=1 && rect.maxY>=preview.bounds.height-1
        }
        func wheel(_ delta:Int32) {
            let point=preview.convert(NSPoint(x:preview.bounds.midX,y:preview.bounds.midY),to:preview.superview)
            guard let target=preview.hitTest(point),let event=scrollWheelEvent(units:.pixel,delta:delta) else {
                fail("Missing hit-tested preview wheel receiver")
            }
            target.scrollWheel(with:event)
        }
        wait(1500,{controller.hasPreparedDocument && !preview.hasPendingPresentation && preview.lastRevision==document.revision}) {
            let sourceOrigin=source.viewportOrigin
            let initialRange=preview.displayedSourceRange!
            @MainActor func step(_ index:Int) {
                if index==180 {
                    check(preview.clipOrigin<1,"Reverse preview scrolling did not return to the top")
                    // Outrun asynchronous publication in one event, then reverse
                    // through hit testing while the old bitmap is out of view.
                    wheel(-12000)
                    let beforeReverse=preview.clipOrigin
                    wheel(160)
                    check(abs(preview.clipOrigin-(beforeReverse-160))<1,
                        "Exposed preview canvas swallowed a reverse wheel event")
                    wait(800,{settled()}) {
                        let rect=preview.convert(preview.previewView.bounds,from:preview.previewView)
                        check(rect.minY<=1 && rect.maxY>=preview.bounds.height-1,
                            "A large independent scroll did not load its destination")
                        check(abs(source.viewportOrigin-sourceOrigin)<0.01,"A large preview scroll moved the editor")
                        source.debugScrollViewport(by:80)
                        wait(800,{!preview.debugIsIndependentlyScrolled && preview.coversSourceViewport &&
                            preview.debugScrollMapError.map{abs($0)<0.01}==true}) {
                            print("PREVIEW WINDOW SCROLL INTEGRATION PASSED");fflush(nil);_exit(EXIT_SUCCESS)
                        }
                    }
                    return
                }
                if index==90 {
                    check((preview.displayedSourceRange?.location ?? 0)>initialRange.location,
                        "Preview scrolling never replenished its mounted window")
                }
                wheel(index<90 ? -160:160)
                DispatchQueue.main.asyncAfter(deadline:.now()+0.06) {
                    wait(800,{settled()}) {
                        let rect=preview.convert(preview.previewView.bounds,from:preview.previewView)
                        check(rect.minY<=1 && rect.maxY>=preview.bounds.height-1,
                            "Preview scrolled past its mounted HTML: rect=\(rect), \(preview.debugGeometry())")
                        check(!preview.isShowingLoadingState,"Independent preview exposed source-coverage loading state")
                        check(abs(source.viewportOrigin-sourceOrigin)<0.01,"Preview scrolling moved the editor")
                        check(!preview.displaysCompleteDocument,"Preview scrolling mounted the entire document")
                        step(index+1)
                    }
                }
            }
            step(0)
        }
    }

    private static func verifyPreviewSideScrolling(_ controller:EditorWindowController,document:MarkdownDocument,
        wait:@escaping(Int,@escaping()->Bool,String,@escaping()->Void)->Void,completion:@escaping()->Void) {
        let source=controller.source,preview=controller.preview
        let marker=(document.source.string as NSString).range(of:"## Section 36 —").location
        guard marker != NSNotFound else{fail("Missing preview-scroll regression fixture")}
        source.debugAlignViewport(at:marker,viewportY:source.bounds.height/2)
        wait(800,{preview.coversSourceViewport && preview.debugScrollMapError.map{abs($0)<0.01}==true},
            "Preview-scroll regression did not reach its aligned starting point") {
            let sourceOrigin=source.viewportOrigin,previewOrigin=preview.clipOrigin
            guard let lineEvent=scrollWheelEvent(units:.line,delta:-1),
                  !lineEvent.hasPreciseScrollingDeltas else {
                fail("Could not create a non-precise mouse-wheel event")
            }
            preview.previewView.scrollWheel(with:lineEvent)
            check(abs(preview.clipOrigin-(previewOrigin+source.verticalLineScroll))<0.01,
                "Preview treated a mouse-wheel line as one pixel: before=\(previewOrigin), " +
                "after=\(preview.clipOrigin), lineScroll=\(source.verticalLineScroll)")
            guard let pixelEvent=scrollWheelEvent(units:.pixel,delta:-7),
                  pixelEvent.hasPreciseScrollingDeltas else {
                fail("Could not create a precise trackpad-style scroll event")
            }
            let lineOrigin=preview.clipOrigin
            preview.previewView.scrollWheel(with:pixelEvent)
            check(abs(preview.clipOrigin-(lineOrigin+7))<0.01,
                "Preview scaled a precise scrolling delta")
            preview.debugScrollViewport(by:120)
            check(abs(source.viewportOrigin-sourceOrigin)<0.01,
                "Scrolling over the preview moved the source viewport")
            check(preview.debugIsIndependentlyScrolled && preview.clipOrigin>previewOrigin+100,
                "Scrolling over the preview did not move the preview independently")
            let detachedOrigin=preview.clipOrigin
            preview.moveViewport()
            check(abs(preview.clipOrigin-detachedOrigin)<0.01,
                "An unrelated preview update discarded the independent preview position")
            source.debugScrollViewport(by:80)
            wait(800,{!preview.debugIsIndependentlyScrolled &&
                preview.debugScrollMapError.map{abs($0)<0.01}==true},
                "Source movement did not restore source/preview alignment") {
                preview.debugScrollViewport(by:120)
                check(preview.debugIsIndependentlyScrolled,
                    "The preview could not detach again before the edit regression")
                let revision=document.revision+1
                document.replace(NSRange(location:document.source.count,length:0),with:"\n")
                wait(800,{document.revision==revision && preview.lastRevision==revision &&
                    !preview.debugIsIndependentlyScrolled &&
                    preview.debugScrollMapError.map{abs($0)<0.01}==true},
                    "An off-screen model edit did not restore source-driven alignment " +
                    "(expectedRevision=\(revision), documentRevision=\(document.revision), " +
                    "previewRevision=\(preview.lastRevision), \(preview.debugGeometry()))") {
                    completion()
                }
            }
        }
    }
    private static func verifyPresentationFailureRecovery(_ controller:EditorWindowController,
        wait:@escaping(Int,@escaping()->Bool,String,@escaping()->Void)->Void,completion:@escaping()->Void) {
        let preview=controller.preview
        let failures=preview.presentationFailureCount,revision=preview.lastRevision
        preview.debugFailNextPresentation()
        preview.fontSize += 0.5
        wait(100,{preview.presentationFailureCount==failures+1 &&
            preview.lastRevision==revision},"Ultralight did not recover from a failed presentation") {
            check(preview.retainedPresentationAfterFailure,
                "A failed replacement must retain the committed presentation without a loading mask")
            check(preview.previewView.debugText.contains("Markato"),
                "Recovery must publish the requested document through the normal presentation path")
            completion()
        }
    }
    private static func verifyTopResizeAnchor(_ controller:EditorWindowController,
        wait:@escaping(Int,@escaping()->Bool,String,@escaping()->Void)->Void,completion:@escaping()->Void) {
        guard let window=controller.window,let previewTop=controller.preview.debugFirstHeadingViewportY else {
            fail("Missing first heading geometry before resize")
        }
        check(!controller.split.preservesContentDuringLiveResize,
            "The editor split must redraw its panes instead of preserving stale live-resize pixels")
        let original=window.contentLayoutRect.size
        let sourceTop=controller.source.debugFirstLineViewportY
        let sizes=[NSSize(width:original.width-240,height:original.height-135),
            NSSize(width:original.width-160,height:original.height-90),
            NSSize(width:original.width-80,height:original.height-45),original,
            NSSize(width:original.width+80,height:original.height+45),
            NSSize(width:original.width+160,height:original.height+90),
            NSSize(width:original.width+240,height:original.height+135)]
        let notification=Notification(name:NSWindow.willStartLiveResizeNotification,object:window)
        controller.windowWillStartLiveResize(notification)
        func step(_ index:Int) {
            guard index<sizes.count else {
                controller.windowDidEndLiveResize(Notification(name:NSWindow.didEndLiveResizeNotification,object:window))
                wait(500,{controller.preview.debugFirstHeadingViewportY==previewTop},
                    "Preview top did not settle after live resize") {
                    window.contentView?.layoutSubtreeIfNeeded();window.displayIfNeeded()
                    check(controller.source.debugFirstLineViewportY==sourceTop,
                        "Source top moved when the resized presentation committed")
                    check(controller.source.isResizePositionPinned,
                        "Source top lock was dropped after resize completion")
                    let resizedPreviewTop=controller.preview.debugFirstHeadingViewportY
                    check(resizedPreviewTop==previewTop,
                        "Preview top moved when the resized presentation committed: before=\(previewTop), after=\(String(describing:resizedPreviewTop)), \(controller.preview.debugResizeAnchorState)")
                    completion()
                }
                return
            }
            window.setContentSize(sizes[index])
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            check(controller.preview.previewView.debugPaintedBitmapTop==0,
                "Cached preview bitmap moved away from the viewport top during resize")
            // Width changes schedule TextKit layout and an Ultralight frame.
            // Inspect after both have had an opportunity to adjust their clips.
            wait(500,{controller.preview.debugFirstHeadingViewportY==previewTop},
                "Preview first heading did not settle during live resize") {
                window.contentView?.layoutSubtreeIfNeeded();window.displayIfNeeded()
                check(controller.preview.previewView.debugPaintedBitmapTop==0,
                    "Replacement preview bitmap moved away from the viewport top after resize")
                check(controller.source.debugFirstLineViewportY==sourceTop,
                    "Source first heading moved after deferred top-anchored live-resize work")
                guard let currentPreviewTop=controller.preview.debugFirstHeadingViewportY else {
                    fail("Preview first heading disappeared during top-anchored live resize")
                }
                check(currentPreviewTop==previewTop,
                    "Preview first heading moved after deferred top-anchored live-resize work")
                step(index+1)
            }
        }
        step(0)
    }
    private static func continueAfterTopResize(_ controller:EditorWindowController,document:MarkdownDocument,
        startupCount:Int,wait:@escaping(Int,@escaping()->Bool,String,@escaping()->Void)->Void) {
        let preview=controller.preview,source=controller.source
            source.reveal(document.source.count,alignment:.minimalReveal)
            wait(800,{controller.hasPreparedDocument && preview.coversSourceViewport && !preview.isShowingLoadingState &&
                preview.displayedSourceRange.map{NSMaxRange($0)>=document.source.count-1}==true},
                "A cached deep jump did not publish") {
                check(!preview.displaysCompleteDocument,
                    "A deep jump after background completion must keep the browser DOM bounded")
                check(controller.hasPreparedDocument,"The deep jump should use the fully prepared retained tree")
                let retainedFrame=preview.committedFrameID
                let crossRevisionCommits=preview.crossRevisionCommitCount
                let transientRevision=document.revision+1
                document.parser.debugFailNextRequests()
                document.replace(NSRange(location:document.source.count,length:0),with:"\n\n## TRANSIENT_PARSE_EDIT\n\nRecovered automatically.\n")
                check(!preview.isShowingLoadingState,
                    "An edit must retain the committed preview without flashing the loading layer")
                check(preview.committedFrameID==retainedFrame,
                    "An edit must leave the committed frame visible while its replacement prepares")
                source.reveal(document.source.count,alignment:.minimalReveal)
                wait(800,{document.revision==transientRevision && preview.lastRevision==transientRevision &&
                    preview.previewView.debugText.contains("TRANSIENT_PARSE_EDIT")},"Transient parser failure did not recover") {
                    check(preview.crossRevisionCommitCount>crossRevisionCommits,
                        "The edit did not commit a cross-revision preview replacement")
                    check(preview.committedFrameID>retainedFrame,
                        "A cross-revision edit did not publish a new atomic preview frame")
                    check(!controller.isShowingParseError,"A successful automatic retry must clear the parse error")
                    let retainedRevision=preview.displayedDocumentRevision,repeatedRevision=document.revision+1
                    document.parser.debugFailNextRequests(2)
                    document.replace(NSRange(location:document.source.count,length:0),with:"\n\n## REPEATED_PARSE_EDIT\n\nRecovered manually.\n")
                    source.reveal(document.source.count,alignment:.minimalReveal)
                    wait(800,{controller.isShowingParseError},"Repeated parser failure did not expose Retry") {
                        check(preview.displayedDocumentRevision==retainedRevision,
                            "Repeated parser failure must retain the last successful preview revision")
                        check(preview.previewView.debugText.contains("TRANSIENT_PARSE_EDIT"),
                            "Repeated parser failure discarded the last successful preview: \(preview.debugGeometry())")
                        check(!preview.isShowingLoadingState,
                            "Repeated parser failure covered the retained preview with Loading: \(preview.debugGeometry())")
                        controller.debugRetryFailedParse()
                        wait(800,{document.revision==repeatedRevision && preview.lastRevision==repeatedRevision &&
                            preview.previewView.debugText.contains("REPEATED_PARSE_EDIT")},"Manual parser retry did not recover") {
                            continueAfterRecoveredParse(controller,document:document,startupCount:startupCount,wait:wait)
                        }
                    }
                }
            }
    }
    private static func verifyMiddleResizeAnchor(_ controller:EditorWindowController,document:MarkdownDocument,
        wait:@escaping(Int,@escaping()->Bool,String,@escaping()->Void)->Void,completion:@escaping()->Void) {
        guard let window=controller.window else{fail("Missing resize regression window")}
        let source=controller.source,preview=controller.preview
        source.reveal(0,alignment:.top)
        window.contentView?.layoutSubtreeIfNeeded();window.displayIfNeeded()
        let beforeNoMotionX=source.debugTextViewportX
        controller.windowWillStartLiveResize(Notification(name:NSWindow.willStartLiveResizeNotification,object:window))
        controller.windowDidEndLiveResize(Notification(name:NSWindow.didEndLiveResizeNotification,object:window))
        window.contentView?.layoutSubtreeIfNeeded();window.displayIfNeeded()
        check(abs(source.debugTextViewportX-beforeNoMotionX)<0.1,
            "No-motion resize shifted source text horizontally: before=\(beforeNoMotionX), after=\(source.debugResizeState)")
        DispatchQueue.main.asyncAfter(deadline:.now()+0.06) {
        window.contentView?.layoutSubtreeIfNeeded();window.displayIfNeeded()
        check(abs(source.debugTextViewportX-beforeNoMotionX)<0.1,
            "Deferred no-motion resize shifted source text horizontally: before=\(beforeNoMotionX), after=\(source.debugResizeState)")
        check(abs(source.canvas.frame.width-source.scroll.contentSize.width)<0.1,
            "Source document width did not track the scrollable viewport after scroller retile")
        let text=document.source.string as NSString
        let section35=text.range(of:"## Section 35 — observing a changing landscape")
        let formulaSearch=section35.location==NSNotFound ? NSRange(location:0,length:0):
            NSRange(location:section35.location,length:text.length-section35.location)
        let formulaOffset=text.range(of:"a(t) &= a",options:[],range:formulaSearch).location
        guard formulaOffset != NSNotFound,let formulaBlockID=controller.debugBlockID(at:formulaOffset) else {
            fail("Missing Section 35 formula fixture")
        }
        let formulaSelector="section[data-id='\(formulaBlockID)'] .katex-display"
        source.debugAlignViewport(at:formulaOffset,viewportY:96)
        preview.moveViewport()
        wait(800,{preview.coversSourceViewport &&
            abs((preview.previewView.geometry()?.width ?? 0)-preview.bounds.width)<1 &&
            preview.debugScrollMapError.map{abs($0)<0.01}==true},
            "The middle viewport did not settle before resize: covers=\(preview.coversSourceViewport), webWidth=\(preview.previewView.geometry()?.width ?? -1), boundsWidth=\(preview.bounds.width), mapError=\(String(describing:preview.debugScrollMapError)), \(preview.debugGeometry())") {
            let original=window.contentLayoutRect.size
            guard let formulaRect=preview.debugElementViewportRect(formulaSelector),
                  formulaRect.minY<100,formulaRect.maxY>0 else {
                fail("Formula was not at the preview top before live resize: \(String(describing:preview.debugElementViewportRect(formulaSelector)))")
            }
            let formulaY=formulaRect.minY
            controller.windowWillStartLiveResize(Notification(name:NSWindow.willStartLiveResizeNotification,object:window))
            var committedDOMErrors=[CGFloat](),committedFormulaErrors=[CGFloat]()
            preview.debugPresentationCommitted={
                if let y=preview.debugDOMResizeAnchorViewportY,
                   let target=preview.debugDOMResizeAnchorTargetViewportY {
                    committedDOMErrors.append(abs(y-target))
                }
                if let rect=preview.debugElementViewportRect(formulaSelector) {
                    committedFormulaErrors.append(abs(rect.minY-formulaY))
                }
            }
            let anchor=source.debugRenderedViewportAnchor
            guard let sourceY=source.debugRenderedViewportY(for:anchor),
                  preview.debugDOMResizeAnchorViewportY != nil,
                  preview.debugDOMResizeAnchorTargetViewportY != nil else {
                fail("Could not capture both resize anchors")
            }
            @MainActor func assertAnchors(_ stage:String) {
                check(source.debugRenderedViewportY(for:anchor).map{abs($0-sourceY)<1}==true,
                    "Source visible top moved \(stage): \(source.debugResizeState)")
            }
            let sizes=[NSSize(width:original.width-190,height:original.height)]
            @MainActor func step(_ index:Int) {
                guard index<sizes.count else {
                    window.contentView?.layoutSubtreeIfNeeded();window.displayIfNeeded()
                    let before=capture(source.scroll.contentView)
                    let previewBefore=capture(preview)
                    writeVisualCapture(before,suffix:"before-release")
                    writeVisualCapture(previewBefore,suffix:"preview-before-release")
                    controller.windowDidEndLiveResize(Notification(name:NSWindow.didEndLiveResizeNotification,object:window))
                    check(!preview.isShowingLoadingState,
                        "Resize release masked the already reflowed preview")
                    check(source.debugRenderedViewportY(for:anchor).map{abs($0-sourceY)<1}==true,
                        "Source visible top moved at mouse-up: \(source.debugResizeState)")
                    check(visualVerticalShift(previewBefore,capture(preview),maxShift:40)==0,
                        "Preview pixels moved at mouse-up")
                    assertAnchors("at mouse-up")
                    wait(800,{!preview.hasPendingPresentation &&
                        abs((preview.previewView.geometry()?.width ?? 0)-preview.bounds.width)<1},
                        "Final formula resize presentation did not settle after mouse-up") {
                        window.contentView?.layoutSubtreeIfNeeded();window.displayIfNeeded()
                        let after=capture(source.scroll.contentView)
                        let previewAfter=capture(preview)
                        check(!preview.isShowingLoadingState,
                            "Deferred resize release masked the preview")
                        writeVisualCapture(after,suffix:"after-release")
                        writeVisualCapture(previewAfter,suffix:"preview-after-release")
                        assertAnchors("after deferred mouse-up layout")
                        check(preview.debugElementViewportRect(formulaSelector).map{abs($0.minY-formulaY)<1}==true,
                            "Visible formula moved after mouse-up settlement: before=\(formulaRect), after=\(String(describing:preview.debugElementViewportRect(formulaSelector))), \(preview.debugResizeAnchorState)")
                        preview.debugPresentationCommitted=nil
                        check(!committedDOMErrors.isEmpty && committedDOMErrors.allSatisfy{$0<1},
                            "A committed outer-resize frame moved its DOM anchor: \(committedDOMErrors)")
                        check(committedFormulaErrors.count==committedDOMErrors.count &&
                              committedFormulaErrors.allSatisfy{$0<1},
                            "A committed outer-resize frame moved or omitted the visible formula: DOM=\(committedDOMErrors), formula=\(committedFormulaErrors)")
                        // Continue the broader integration scenario at its
                        // established geometry. This is a new resize after the
                        // mouse-up invariant above has already been checked.
                        window.setContentSize(NSSize(width:sizes[index-1].width-60,
                            height:sizes[index-1].height-30))
                        window.contentView?.layoutSubtreeIfNeeded();window.displayIfNeeded()
                        DispatchQueue.main.asyncAfter(deadline:.now()+0.06) {completion()}
                    }
                    return
                }
                window.setContentSize(sizes[index])
                window.contentView?.layoutSubtreeIfNeeded();window.displayIfNeeded()
                DispatchQueue.main.asyncAfter(deadline:.now()+0.04) {
                    window.contentView?.layoutSubtreeIfNeeded();window.displayIfNeeded()
                    assertAnchors("during resize frame \(index)")
                    step(index+1)
                }
            }
            step(0)
        }
        }
    }
    private static func continueAfterRecoveredParse(_ controller:EditorWindowController,document:MarkdownDocument,
        startupCount:Int,wait:@escaping(Int,@escaping()->Bool,String,@escaping()->Void)->Void) {
        verifyParagraphInsertionStability(controller,document:document,wait:wait) {
            verifyTypingStability(controller,document:document,wait:wait) {
                continueAfterTyping(controller,document:document,startupCount:startupCount,wait:wait)
            }
        }
    }
    private static func verifyClickEditAlignment(_ controller:EditorWindowController,document:MarkdownDocument,
        wait:@escaping(Int,@escaping()->Bool,String,@escaping()->Void)->Void,completion:@escaping()->Void) {
        guard let window=controller.window else{fail("Missing click/edit regression window")}
        let source=controller.source,preview=controller.preview
        let marker="### Measurements at station 36"
        let initial=(document.source.string as NSString).range(of:marker).location
        guard initial != NSNotFound else{fail("Missing Section 36 click/edit regression fixture")}
        source.debugAlignViewport(at:initial,viewportY:source.bounds.height/2)
        wait(800,{preview.coversSourceViewport && preview.debugScrollMapError.map{abs($0)<0.01}==true},
            "Mid-document viewport did not center before click/edit regression; sourceComplete=\(source.debugHasCompleteLayout); source=\(source.debugResizeState)") {
            let size=window.contentLayoutRect.size
            controller.windowWillStartLiveResize(Notification(name:NSWindow.willStartLiveResizeNotification,object:window))
            window.setContentSize(NSSize(width:size.width-96,height:size.height))
            window.contentView?.layoutSubtreeIfNeeded();window.displayIfNeeded()
            controller.windowDidEndLiveResize(Notification(name:NSWindow.didEndLiveResizeNotification,object:window))
            wait(800,{abs((preview.previewView.geometry()?.width ?? 0)-preview.bounds.width)<1},
                "Click/edit regression resize did not settle") {
                let center=source.debugRenderedOffset(atViewportY:source.bounds.height/2)
                let text=document.source.string as NSString
                let search=NSRange(location:max(0,center-2000),length:min(text.length,center+2000)-max(0,center-2000))
                var cursor=search.location,candidates=[(offset:Int,distance:CGFloat)]()
                while cursor<NSMaxRange(search) {
                    let range=text.range(of:"\n\n",options:[],range:NSRange(location:cursor,length:NSMaxRange(search)-cursor))
                    if range.location==NSNotFound {break}
                    let offset=NSMaxRange(range)
                    if let y=source.debugRenderedViewportY(for:offset) {
                        candidates.append((offset,abs(y-source.alignmentOffset)))
                    }
                    cursor=max(cursor+1,offset)
                }
                guard let insertion=candidates.min(by:{$0.distance<$1.distance})?.offset else {
                    fail("Missing paragraph boundary at the reading anchor")
                }
                let beforeClick=source.viewportOrigin
                source.debugClickInsertionPoint(at:insertion)
                check(abs(source.viewportOrigin-beforeClick)<0.01,
                    "Clicking the editor after resize moved its viewport (\(beforeClick) -> \(source.viewportOrigin))")
                source.textView.insertText("What's\n\n",replacementRange:source.textView.selectedRange())
                let editDestinationY=source.editAnchorViewportY
                wait(800,{preview.lastRevision==document.revision &&
                    preview.debugParagraphViewportY(containing:"What's") != nil},
                    "Typed click/edit paragraph did not reach the preview") {
                    let sourceY=source.debugRenderedViewportY(for:insertion)
                    let previewY=preview.debugParagraphViewportY(containing:"What's")
                    check(previewY.map{abs($0-editDestinationY)<32}==true,
                        "Typed paragraph did not reach its one-shot edit destination (source \(String(describing:sourceY)), preview \(String(describing:previewY)), destination \(editDestinationY), mapError \(String(describing:preview.debugScrollMapError)), \(preview.debugGeometry()))")
                    let editOrigin=preview.clipOrigin
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.2) {
                        window.contentView?.layoutSubtreeIfNeeded();window.displayIfNeeded()
                        let settledSourceY=source.debugRenderedViewportY(for:insertion)
                        let settledPreviewY=preview.debugParagraphViewportY(containing:"What's")
                        let previewStayedPut:Bool
                        if let before=previewY,let after=settledPreviewY {previewStayedPut=abs(after-before)<1}
                        else {previewStayedPut=false}
                        check(abs(preview.clipOrigin-editOrigin)<1 &&
                              previewStayedPut,
                            "Passive publication or source geometry corrected the edit jump " +
                            "(source \(String(describing:settledSourceY)), preview \(String(describing:settledPreviewY)), " +
                            "origin \(editOrigin) -> \(preview.clipOrigin), destination=\(editDestinationY), " +
                            "mapError=\(String(describing:preview.debugScrollMapError)), \(preview.debugGeometry()))")
                        let beforeScroll=preview.clipOrigin
                        source.beginScrollGesture()
                        source.debugPrepareForUserScroll()
                        source.debugScrollViewport(by:80)
                        source.endScrollGesture()
                        wait(800,{preview.debugScrollMapError.map{abs($0)<0.01}==true &&
                            abs(preview.clipOrigin-beforeScroll)>1},
                            "Explicit source scrolling did not resume source-to-preview alignment") {
                            if let content=window.contentView {
                                writeVisualCapture(capture(content),suffix:"after-click-edit")
                            }
                            completion()
                        }
                    }
                }
            }
        }
    }
    private static func verifyParagraphInsertionStability(_ controller:EditorWindowController,document:MarkdownDocument,
        wait:@escaping(Int,@escaping()->Bool,String,@escaping()->Void)->Void,completion:@escaping()->Void) {
        let preview=controller.preview,source=controller.source,following="Recovered manually."
        let location=(document.source.string as NSString).range(of:following).location
        guard location != NSNotFound else{fail("Missing paragraph insertion fixture")}
        source.reveal(location,alignment:.top)
        wait(800,{preview.coversSourceViewport && preview.debugParagraphViewportY(containing:following) != nil},
            "The following paragraph was not visible before insertion") {
            let retainedFrame=preview.committedFrameID
            var committedPositions=[CGFloat]()
            preview.debugPresentationCommitted = {
                if preview.displayedDocumentRevision==document.revision,
                   let y=preview.debugParagraphViewportY(containing:following) {committedPositions.append(y)}
            }
            source.textView.setSelectedRange(NSRange(location:location,length:0))
            source.textView.insertText("Inserted paragraph.\n\n",replacementRange:source.textView.selectedRange())
            check(!preview.isShowingLoadingState,
                "A paragraph insertion must retain the committed preview without a loading flash")
            check(preview.committedFrameID==retainedFrame,
                "A paragraph insertion must remain offscreen until its replacement is ready")
            wait(800,{preview.lastRevision==document.revision &&
                preview.previewView.debugText.contains("Inserted paragraph.")},
                "The inserted paragraph did not reach the preview") {
                guard let settled=preview.debugParagraphViewportY(containing:following) else {
                    fail("The following paragraph disappeared after insertion")
                }
                DispatchQueue.main.asyncAfter(deadline:.now()+0.3) {
                    guard let after=preview.debugParagraphViewportY(containing:following) else {
                        fail("The following paragraph disappeared while geometry settled")
                    }
                    check(!committedPositions.isEmpty,
                        "The paragraph insertion did not publish a measured preview frame")
                    check(abs(after-settled)<0.5,
                        "The following paragraph moved after the insertion frame committed")
                    // The paragraph now exists. A second Enter changes source
                    // metadata but must still publish one coherent frame.
                    let paragraph="Inserted paragraph."
                    let paragraphEnd=location+(paragraph as NSString).length
                    let previousFrame=preview.committedFrameID
                    var enterPositions=[CGFloat]()
                    preview.debugPresentationCommitted = {
                        if preview.displayedDocumentRevision==document.revision,
                           let y=preview.debugParagraphViewportY(containing:following) {enterPositions.append(y)}
                    }
                    source.textView.setSelectedRange(NSRange(location:paragraphEnd,length:0))
                    source.textView.insertText("\n",replacementRange:source.textView.selectedRange())
                    check(!preview.isShowingLoadingState,
                        "An extra paragraph separator must not flash the loading layer")
                    wait(800,{preview.lastRevision==document.revision},
                        "The extra paragraph separator did not reach the preview") {
                        check(preview.committedFrameID>previousFrame,
                            "An extra paragraph separator must publish a coherent preview frame")
                        DispatchQueue.main.asyncAfter(deadline:.now()+0.3) {
                            preview.debugPresentationCommitted=nil
                            guard let afterEnter=preview.debugParagraphViewportY(containing:following) else {
                                fail("The following paragraph disappeared after the extra Enter")
                            }
                            check(enterPositions.last.map{abs(afterEnter-$0)<0.5}==true,
                                "The following paragraph moved after the extra Enter settled")
                            completion()
                        }
                    }
                }
            }
        }
    }
    private static func verifyTypingStability(_ controller:EditorWindowController,document:MarkdownDocument,
        wait:@escaping(Int,@escaping()->Bool,String,@escaping()->Void)->Void,completion:@escaping()->Void) {
        let preview=controller.preview,source=controller.source
        source.reveal(document.source.count,alignment:.minimalReveal)
        source.textView.setSelectedRange(NSRange(location:document.source.count,length:0))
        let characters=Array(" flickercheck")
        var expected=""
        func verifyBurst() {
            let burst=Array(" burstpreview")
            let initialRevision=document.revision
            let retainedFrame=preview.committedFrameID
            let crossRevisionCommits=preview.crossRevisionCommitCount
            expected.append(burst[0])
            source.textView.insertText(String(burst[0]),replacementRange:source.textView.selectedRange())
            wait(800,{preview.isRenderingPresentation || preview.previewView.hasUncommittedPresentation},
                "A burst's leading keystroke did not start preview presentation") {
                let started=DispatchTime.now().uptimeNanoseconds
                for character in burst.dropFirst() {
                    expected.append(character)
                    source.textView.insertText(String(character),replacementRange:source.textView.selectedRange())
                }
                check(document.revision==initialRevision+burst.count,
                    "A typing burst must preserve every source revision")
                check(preview.committedFrameID==retainedFrame,
                    "A typing burst must retain the old coherent frame until the latest revision is ready")
                let latestRevision=document.revision
                wait(800,{preview.lastRevision==latestRevision && preview.previewView.debugText.contains(expected)},
                    "The latest typing-burst revision did not reach the preview") {
                    let latencyMs=Double(DispatchTime.now().uptimeNanoseconds-started)/1_000_000
                    check(preview.crossRevisionCommitCount==crossRevisionCommits+1,
                        "Obsolete typing-burst revisions must not be presented before the latest edit")
                    check(preview.committedFrameID==retainedFrame+1,
                        "A typing burst must publish exactly one replacement frame")
                    check(latencyMs<100,
                        "Latest-edit preview latency was \(latencyMs) ms; obsolete work delayed publication")
                    completion()
                }
            }
        }
        func step(_ index:Int) {
            guard index<characters.count else {verifyBurst();return}
            let previousRevision=document.revision
            let retainedFrame=preview.committedFrameID
            let crossRevisionCommits=preview.crossRevisionCommitCount
            expected.append(characters[index])
            source.textView.insertText(String(characters[index]),replacementRange:source.textView.selectedRange())
            check(document.revision==previousRevision+1,"A simulated keystroke must create one document revision")
            check(!preview.isShowingLoadingState,
                "A keystroke must retain the committed preview without flashing the loading layer")
            check(preview.committedFrameID==retainedFrame,
                "A keystroke must not replace the visible frame before rendering finishes")
            wait(800,{preview.lastRevision==document.revision && preview.previewView.debugText.contains(expected)},
                "A simulated keystroke did not reach the preview") {
                check(preview.crossRevisionCommitCount>crossRevisionCommits,
                    "A simulated keystroke did not commit a preview replacement")
                check(preview.committedFrameID>retainedFrame,
                    "A simulated keystroke did not publish a new coherent frame")
                step(index+1)
            }
        }
        step(0)
    }
    private static func continueAfterTyping(_ controller:EditorWindowController,document:MarkdownDocument,
        startupCount:Int,wait:@escaping(Int,@escaping()->Bool,String,@escaping()->Void)->Void) {
        let preview=controller.preview,source=controller.source
        check(preview.preparedFragmentCount>0,"A visible edit must retain a rendered presentation")
        guard let window=controller.window else{fail("Missing resize window")}
        let oldSize=window.contentLayoutRect.size
        controller.windowWillStartLiveResize(Notification(name:NSWindow.willStartLiveResizeNotification,object:window))
        window.setContentSize(NSSize(width:oldSize.width-146,height:oldSize.height))
        window.contentView?.layoutSubtreeIfNeeded()
        controller.windowDidEndLiveResize(Notification(name:NSWindow.didEndLiveResizeNotification,object:window))
        wait(300,{abs((preview.previewView.geometry()?.width ?? 0)-preview.bounds.width)<=1},
            "Ultralight did not settle after resize") {
            wait(800,{controller.hasPreparedDocument && controller.hasMeasuredPreviewDocument &&
                preview.lastRevision==document.revision},
                "Edited document did not finish background measurement before cached navigation (\(controller.debugPreparationState))") {
                let completeFrame=preview.committedFrameID
                source.reveal(0,alignment:.top)
                wait(800,{preview.coversSourceViewport && preview.previewView.debugText.contains("Markato")},
                    "Return to the cached first viewport failed") {
                    check(!preview.displaysCompleteDocument,
                        "Returning to the top after background completion must retain a bounded presentation")
                    check(preview.committedFrameID>completeFrame,
                        "Returning to the top must publish the destination's bounded window")
                    check(startupCount>0,"Startup must mount semantic entries")
                    print("INTEGRATION PASSED: prioritized first view, complete background geometry, presentation recovery, automatic and manual parse recovery, retained stale preview, cached navigation, stable paragraph insertion, rapid typing, edit, resize, and return-to-top scrolling")
                    if CommandLine.arguments.contains("--diagnostics") {
                        try? TimingDiagnostics.shared.snapshot().json().write(to:URL(fileURLWithPath:"/private/tmp/markato-ultralight-integration-timings.json"),options:.atomic)
                    }
                    fflush(nil);_exit(EXIT_SUCCESS)
                }
            }
        }
    }
    private static func verifyLayoutIndex() {
        let doc=MarkdownDocument();fixtureDocuments.append(doc)
        doc.setInitialText((0..<2000).map{"Line \($0): "+String(repeating:"wrapped Unicode 🧮 text ",count:5)+"\r\n"}.joined())
        let model=PreparedDocument(),source=SourceEditor(document:doc,prepared:model)
        let window=NSWindow(contentRect:NSRect(x:0,y:0,width:520,height:400),styleMask:[.titled],backing:.buffered,defer:false)
        window.contentView=source;source.frame=window.contentLayoutRect;source.layoutSubtreeIfNeeded()
        doc.edited={selection,_,edit in source.documentEdited(selection:selection,edit:edit)}
        let prefix=source.debugMeasuredPosition(for:500)
        func validate(_ stage:Int) {
            check(model.sourceLayout.length==doc.source.count,"Measured index must cover the current source after edit \(stage): index=\(model.sourceLayout.length), source=\(doc.source.count), dirty=\(source.debugResizeState)")
            let manager=source.textView.layoutManager!
            for offset in stride(from:0,to:doc.source.count,by:137) {
                let glyph=manager.glyphIndexForCharacter(at:offset)
                let native=manager.lineFragmentUsedRect(forGlyphAt:glyph,effectiveRange:nil)
                check(abs(source.debugMeasuredPosition(for:offset)-native.minY-source.textView.textContainerInset.height)<0.001,"Local edit \(stage): cached wrapped-line coordinates must equal native geometry at \(offset)")
            }
            if stage<4 {check(source.debugMeasuredPosition(for:500)==prefix,"Local edits must retain the measured prefix")}
        }
        func step(_ stage:Int) {
            validate(stage)
            switch stage {
            case 0:
                source.textView.insertText("a long inserted line\r\n**new text**",replacementRange:NSRange(location:doc.source.lineStart(1500)+7,length:4))
            case 1:
                source.textView.insertText("joined",replacementRange:doc.source.lines(1800,1803))
                source.textView.insertText("another\r\nline",replacementRange:NSRange(location:doc.source.lineStart(1000)+3,length:1))
            case 2:
                source.textView.insertText("\r\nLast 🧮 paragraph.",replacementRange:NSRange(location:doc.source.count,length:0))
            case 3:
                source.applyHighlights([SyntaxSpan(kind:"ATXHeading1",from:doc.source.lineStart(1600),to:doc.source.lineStart(1601))],in:doc.source.lines(1600,1601))
            case 4:
                source.frame.size.width=380;source.layoutSubtreeIfNeeded()
            case 5:
                doc.replace(NSRange(location:doc.source.lineStart(900)+4,length:3),with:"model edit\r\n")
            default:
                print("LAYOUT INDEX PASSED: local multiline edits, deletion, Unicode/CRLF, append, typography and resize match independent native glyph coordinates")
                if CommandLine.arguments.contains("--diagnostics") {
                    try? TimingDiagnostics.shared.snapshot().json().write(to:URL(fileURLWithPath:"/private/tmp/markato-layout-index-timings.json"))
                }
                fflush(nil);_exit(EXIT_SUCCESS)
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.05){step(stage+1)}
        }
        step(0)
    }
}

#endif
