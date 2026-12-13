import AppKit
import CUltralightPreview
import ImageIO
import MarkdownCore

private func deliverOnMainRunLoop(_ block:@escaping()->Void) {
    RunLoop.main.perform(inModes:[.common],block:block)
}

public enum HTMLPreviewResources {
    public static let stylesheetGeneration:UInt64=4
    public static let stylesheet:String = {
        func resource(_ name:String)->String {
            guard let url=Bundle.module.url(forResource:name,withExtension:"css"),
                  let text=try? String(contentsOf:url,encoding:.utf8) else {
                preconditionFailure("Missing HTMLPreview resource: \(name).css")
            }
            return text
        }
        return resource("KaTeX")+resource("Preview")+resource("CodeHighlight")
    }()
}

/// Resolves parser asset tokens to original URLs and reserves local image
/// geometry without decoding image pixels.
public final class HTMLAssetPreparer {
    private var dimensions=[URL:(width:Int,height:Int)?]()
    private let delayImages:Bool
    private let placeholders:Bool
    public init(delayImages:Bool=false,placeholders:Bool=false) {
        self.delayImages=delayImages;self.placeholders=placeholders
    }
    public func prepare(_ html:String,baseURL:URL?)->String {
        guard html.range(of:"<img",options:[.caseInsensitive,.literal]) != nil else{return html}
        var result=html
        for tag in HTMLTag.matches(in:html).reversed() where tag.name=="img" {
            guard let src=tag.attributes["src"] else{continue}
            var value=src.value
            if value.hasPrefix("astra-asset://"),
               let source=URLComponents(string:value)?.queryItems?.first(where:{$0.name=="source"})?.value {
                value=source
            }
            guard !value.isEmpty,let url=URL(string:value,relativeTo:baseURL)?.absoluteURL else{continue}
            let original=String(html[tag.range])
            var prepared=String(html[tag.range.lowerBound..<src.range.lowerBound])
            let resolved=escapeAttribute(url.absoluteString)
            if placeholders,url.isFileURL,!FileManager.default.isReadableFile(atPath:url.path) {
                let alt=tag.attributes["alt"]?.value ?? ""
                let label=escapeAttribute(alt.isEmpty ? url.lastPathComponent:alt)
                    .replacingOccurrences(of:"<",with:"&lt;")
                result.replaceSubrange(tag.range,with:"<span data-missing-image=\"\(resolved)\">⚠ \(label)</span>")
                continue
            }
            if delayImages && tag.attributes["data-astra-delayed-src"]==nil {
                prepared += "src=\"\" data-astra-delayed-src=\"\(resolved)\""
            } else {
                prepared += "src=\"\(resolved)\""
            }
            prepared += html[src.range.upperBound..<tag.range.upperBound]
            if url.isFileURL,let size=imageDimensions(at:url),let close=prepared.lastIndex(of:">") {
                let position=prepared[..<close].last=="/" ? prepared.index(before:close):close
                prepared.insert(contentsOf:dimensionAttributes(in:original,intrinsic:size),at:position)
            }
            result.replaceSubrange(tag.range,with:prepared)
        }
        return result
    }
    private func dimensionAttributes(in tag:String,intrinsic:(width:Int,height:Int))->String {
        let width=dimension("width",in:tag),height=dimension("height",in:tag)
        let hasWidth=hasDimension("width",in:tag),hasHeight=hasDimension("height",in:tag)
        switch (hasWidth,hasHeight) {
        case (false,false):
            return " width=\"\(intrinsic.width)\" height=\"\(intrinsic.height)\""
        case (true,false):
            guard let width else{return ""}
            let height=max(1,Int((Double(width)*Double(intrinsic.height)/Double(intrinsic.width)).rounded()))
            return " height=\"\(height)\""
        case (false,true):
            guard let height else{return ""}
            let width=max(1,Int((Double(height)*Double(intrinsic.width)/Double(intrinsic.height)).rounded()))
            return " width=\"\(width)\""
        case (true,true):return ""
        }
    }
    private func hasDimension(_ name:String,in tag:String)->Bool {
        tag.range(of:"\\b\(name)\\s*=",options:[.regularExpression,.caseInsensitive]) != nil
    }
    private func dimension(_ name:String,in tag:String)->Int? {
        guard let expression=try? NSRegularExpression(
            pattern:"\\b\(name)\\s*=\\s*(?:\"\\s*([0-9]+)\\s*\"|'\\s*([0-9]+)\\s*'|([0-9]+)(?=\\s|/?>))",
            options:[.caseInsensitive]),
              let match=expression.firstMatch(in:tag,range:NSRange(tag.startIndex...,in:tag)) else{return nil}
        for index in 1..<match.numberOfRanges where match.range(at:index).location != NSNotFound {
            guard let range=Range(match.range(at:index),in:tag),let value=Int(tag[range]),value>0 else{return nil}
            return value
        }
        return nil
    }
    private func imageDimensions(at url:URL)->(width:Int,height:Int)? {
        if let cached=dimensions[url] {return cached}
        let value=url.pathExtension.lowercased()=="svg" ? svgDimensions(at:url):rasterDimensions(at:url)
        dimensions[url]=value;return value
    }
    private func rasterDimensions(at url:URL)->(width:Int,height:Int)? {
        guard let source=CGImageSourceCreateWithURL(url as CFURL,nil),
              let properties=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              var width=(properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              var height=(properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width>0,height>0 else{return nil}
        let orientation=(properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        if (5...8).contains(orientation) {swap(&width,&height)}
        return (width,height)
    }
    private func svgDimensions(at url:URL)->(width:Int,height:Int)? {
        guard let data=try? Data(contentsOf:url,options:.mappedIfSafe),
              let text=String(data:data.prefix(65536),encoding:.utf8),
              let svg=text.range(of:#"<svg\b[^>]*>"#,options:[.regularExpression,.caseInsensitive]) else{return nil}
        let tag=String(text[svg])
        func number(_ name:String)->Double? {
            guard let match=tag.range(of:"\\b\(name)\\s*=\\s*['\"]([0-9]+(?:\\.[0-9]+)?)",
                options:[.regularExpression,.caseInsensitive]) else{return nil}
            return tag[match].split(whereSeparator:{$0=="=" || $0=="\"" || $0=="'"}).last.flatMap{Double($0)}
        }
        if let width=number("width"),let height=number("height"),width>0,height>0 {
            return (Int(width.rounded()),Int(height.rounded()))
        }
        guard let match=tag.range(of:#"\bviewBox\s*=\s*['\"][^'\"]+['\"]"#,
            options:[.regularExpression,.caseInsensitive]) else{return nil}
        let numbers=tag[match].split(whereSeparator:{" ='\"\t\r\n".contains($0)}).compactMap{Double($0)}
        guard numbers.count>=4,numbers[2]>0,numbers[3]>0 else{return nil}
        return (Int(numbers[2].rounded()),Int(numbers[3].rounded()))
    }
    private func escapeAttribute(_ value:String)->String {
        value.replacingOccurrences(of:"&",with:"&amp;")
            .replacingOccurrences(of:"\"",with:"&quot;")
            .replacingOccurrences(of:"'",with:"&#39;")
    }
}

public struct HTMLPreviewGeometry:Equatable,Sendable {
    public struct Item:Equatable,Sendable {
        public let id:String
        public let y:CGFloat
        public let height:CGFloat
        /// Offset from this block's top, never from the document root.
        public let landmark:CGFloat?
    }
    public let width:CGFloat
    public let height:CGFloat
    public let items:[Item]
}

public struct HTMLPreviewFlowDisplacement:Sendable {
    public let firstShiftedIndex:Int
    public let delta:CGFloat
}

public struct HTMLPreviewRenderRequest:Sendable {
    public let token:Int
    public let revision:Int
    public let layoutID:PreviewLayoutID
    public let entries:[RenderedEntry]
    public let fontSize:CGFloat
    public let baseURL:URL?
    public let viewportSize:NSSize
    public let scale:CGFloat
    public init(token:Int,revision:Int,layoutID:PreviewLayoutID,entries:[RenderedEntry],fontSize:CGFloat,
        baseURL:URL?,viewportSize:NSSize,scale:CGFloat) {
        self.token=token;self.revision=revision;self.layoutID=layoutID;self.entries=entries
        self.fontSize=fontSize;self.baseURL=baseURL;self.viewportSize=viewportSize
        self.scale=scale
    }
}

public struct HTMLPreviewLayout:Sendable {
    public let token:Int
    public let revision:Int
    public let layoutID:PreviewLayoutID
    public let geometry:HTMLPreviewGeometry
    public let measurements:[PreviewBlockMeasurement]
    public let resizeAnchorScrollY:CGFloat?
}

public final class HTMLPreviewFrame:@unchecked Sendable {
    public enum Cause:Equatable,Sendable {case request,resource}
    public let token:Int
    public let revision:Int
    public let layoutID:PreviewLayoutID
    public let geometry:HTMLPreviewGeometry
    public let measurements:[PreviewBlockMeasurement]
    public let image:CGImage
    public let imageSize:NSSize
    public let baseURL:URL?
    public let cause:Cause
    public let scrollPoint:NSPoint
    public let flowDisplacements:[HTMLPreviewFlowDisplacement]
    public let createdDuringViewportGesture:Bool
    public let resizeAnchorScrollY:CGFloat?
    fileprivate let pixels:Data
    fileprivate init(token:Int,revision:Int,layoutID:PreviewLayoutID,geometry:HTMLPreviewGeometry,
        measurements:[PreviewBlockMeasurement],pixels:Data,image:CGImage,imageSize:NSSize,
        baseURL:URL?,cause:Cause,scrollPoint:NSPoint,
        flowDisplacements:[HTMLPreviewFlowDisplacement],createdDuringViewportGesture:Bool,
        resizeAnchorScrollY:CGFloat?) {
        self.token=token;self.revision=revision;self.layoutID=layoutID;self.geometry=geometry
        self.measurements=measurements;self.pixels=pixels;self.image=image;self.imageSize=imageSize
        self.baseURL=baseURL;self.cause=cause;self.scrollPoint=scrollPoint
        self.flowDisplacements=flowDisplacements
        self.createdDuringViewportGesture=createdDuringViewportGesture
        self.resizeAnchorScrollY=resizeAnchorScrollY
    }
}

private struct HTMLPreviewBitmap {
    let pixels:Data
    let image:CGImage
    let size:NSSize
}

private struct HTMLPreviewPaintResult {
    let bitmap:HTMLPreviewBitmap?
    let frame:HTMLPreviewFrame?
    let scrollPoint:NSPoint
}

private enum HTMLPreviewScrollStep {
    case pending
    case ready(HTMLPreviewPaintResult?)
}

/// All Ultralight state lives on this object's dedicated thread. Tasks are
/// closures over ThreadState so no engine or DOM handle crosses the boundary.
private final class HTMLRendererExecutor {
    fileprivate final class ThreadState {
        let rendersAhead:Bool
        var visibleOrigin:CGFloat=0
        var engine:OpaquePointer?
        var entryIDs=[String]()
        var entries=[RenderedEntry]()
        var geometryItems=[HTMLPreviewGeometry.Item]()
        var exactItemYs=[CGFloat]()
        var flowDisplacements=[HTMLPreviewFlowDisplacement]()
        var viewportGestureActive=false
        var rootWidth:CGFloat=0
        var rootHeight:CGFloat=0
        var pixelSize=(width:UInt32(0),height:UInt32(0),scale:CGFloat(1))
        var mountedHTML=[String]()
        var paintedScrollPoint:NSPoint?
        var pendingScrollPoint:NSPoint?
        var committedPaintToken:Int?
        #if DEBUG
        var lastForcedPaintRevision:Int?
        #endif
        var request:HTMLPreviewRenderRequest?
        var resourceStarted:Date?
        var delayedImagesReadyAt:Date?
        let imageLoadDelay:TimeInterval
        let assets:HTMLAssetPreparer

        init(sdkRoot:String,css:String,imageLoadDelay:TimeInterval,rendersAhead:Bool=true) {
            self.rendersAhead=rendersAhead
            self.imageLoadDelay=max(0,imageLoadDelay)
            assets=HTMLAssetPreparer(delayImages:imageLoadDelay>0,placeholders:true)
            sdkRoot.withCString {root in css.withCString {style in
                engine=astra_ul_surface_create(root,style,1,1,1)
            }}
        }
        deinit {if let engine {astra_ul_surface_destroy(engine)}}

        func layout(_ request:HTMLPreviewRenderRequest)->HTMLPreviewLayout? {
            guard let engine else{return nil}
            // A source revision can have identical rendered output (for
            // example a trailing space). Compare the bounded mounted window,
            // including resolved assets, rather than guessing from the edit.
            var unchanged=rendersAhead && committedPaintToken==nil && paintedScrollPoint != nil &&
                pendingScrollPoint==nil && !needsResourceTicks && self.request?.fontSize==request.fontSize &&
                self.request?.viewportSize==request.viewportSize && self.request?.scale==request.scale &&
                mountedHTML.count==request.entries.count && entries.count==request.entries.count
            var nextHTML=[String]()
            if rendersAhead {nextHTML.reserveCapacity(request.entries.count)}
            self.request=request
            let scale=max(1,request.scale)
            let width=UInt32(max(1,ceil(request.viewportSize.width*scale)))
            // One viewport of pixels on either side of the visible viewport.
            // Storage depends on window size, never on document length. The
            // measurement-only renderer does not allocate this reserve.
            let height=UInt32(max(1,ceil(request.viewportSize.height*scale*(rendersAhead ? 3:1))))
            if width != pixelSize.width || height != pixelSize.height || scale != pixelSize.scale {
                pixelSize=(width,height,scale);astra_ul_surface_resize(engine,width,height,scale)
            }
            #if DEBUG
            let entriesWork=TimingDiagnostics.shared.begin("renderer.layout.entries")
            #endif
            astra_ul_surface_begin_update(engine,request.entries.count,request.fontSize)
            for (index,entry) in request.entries.enumerated() {
                guard let html=entry.fragment.html else {
                    #if DEBUG
                    TimingDiagnostics.shared.end(entriesWork)
                    #endif
                    return nil
                }
                let prepared=assets.prepare(html,baseURL:request.baseURL)
                if rendersAhead {
                    if unchanged {
                        let old=entries[index]
                        unchanged=old.id==entry.id && (old.fragment.from==0)==(entry.fragment.from==0) &&
                            mountedHTML[index].utf8.elementsEqual(prepared.utf8)
                    }
                    nextHTML.append(prepared)
                }
                entry.id.withCString {id in prepared.withCString {body in
                    astra_ul_surface_add_entry(engine,id,body,entry.fragment.from==0)
                }}
            }
            #if DEBUG
            let previousIDs=Set(entryIDs),nextIDs=Set(request.entries.map(\.id))
            TimingDiagnostics.shared.end(entriesWork,values:["revision":Double(request.revision),
                "mountedBlocks":Double(request.entries.count)])
            let commitWork=TimingDiagnostics.shared.begin("renderer.layout.dom")
            #endif
            let committed=astra_ul_surface_commit_update(engine)
            #if DEBUG
            TimingDiagnostics.shared.end(commitWork,values:["revision":Double(request.revision),
                "mountedBlocks":Double(request.entries.count),
                "retainedBlocks":Double(previousIDs.intersection(nextIDs).count),
                "insertedBlocks":Double(nextIDs.subtracting(previousIDs).count),
                "removedBlocks":Double(previousIDs.subtracting(nextIDs).count)])
            #endif
            guard committed else{return nil}
            mountedHTML=nextHTML
            committedPaintToken=request.token
            entries=request.entries;entryIDs=request.entries.map(\.id)
            #if DEBUG
            let geometryWork=TimingDiagnostics.shared.begin("renderer.layout.geometry")
            #endif
            let updatedGeometry=updateGeometry(ids:Set(entryIDs))
            #if DEBUG
            TimingDiagnostics.shared.end(geometryWork,values:["revision":Double(request.revision),
                "mountedBlocks":Double(request.entries.count)])
            #endif
            guard updatedGeometry else{return nil}
            let dirty=drainDirtyIDs()
            // Commit already advanced the renderer. Do not poll for dirty
            // pixels that cannot appear on an unchanged, settled surface.
            // Capture still checks for scroll movement and reads live pixels.
            if unchanged && dirty.isEmpty && !needsResourceTicks {committedPaintToken=nil}
            if astra_ul_surface_pending_resource_count(engine)>0 {
                let now=Date();resourceStarted=now
                delayedImagesReadyAt=imageLoadDelay>0 ? now.addingTimeInterval(imageLoadDelay):nil
            } else {resourceStarted=nil;delayedImagesReadyAt=nil}
            let measurements=makeMeasurements(ids:Set(entryIDs))
            let anchor=resizeAnchorScrollY(engine)
            return HTMLPreviewLayout(token:request.token,revision:request.revision,layoutID:request.layoutID,
                geometry:geometry(),measurements:measurements,resizeAnchorScrollY:anchor)
        }

        private func bufferPoint(for point:NSPoint)->NSPoint {
            visibleOrigin=point.y
            return NSPoint(x:point.x,y:max(0,point.y-(rendersAhead ? (request?.viewportSize.height ?? 0):0)))
        }
        func capture(token:Int,point:NSPoint)->HTMLPreviewFrame? {
            let point=bufferPoint(for:point)
            guard let engine,let request,request.token==token else{return nil}
            let mustPaint=committedPaintToken==token
            #if DEBUG
            if mustPaint {lastForcedPaintRevision=request.revision}
            let paintWork=TimingDiagnostics.shared.begin("renderer.capture.paint")
            #endif
            scrollAndRender(engine,to:point,forcePaint:mustPaint)
            #if DEBUG
            TimingDiagnostics.shared.end(paintWork,values:["revision":Double(request.revision),"forced":mustPaint ? 1:0])
            let geometryWork=TimingDiagnostics.shared.begin("renderer.capture.geometry")
            #endif
            let dirty=drainDirtyIDs()
            let updatedGeometry=dirty.isEmpty || updateGeometry(ids:dirty)
            #if DEBUG
            TimingDiagnostics.shared.end(geometryWork,values:["revision":Double(request.revision),
                "dirtyBlocks":Double(dirty.count)])
            #endif
            if !updatedGeometry {return nil}
            if astra_ul_surface_pending_resource_count(engine)>0,resourceStarted==nil {resourceStarted=Date()}
            #if DEBUG
            let bitmapWork=TimingDiagnostics.shared.begin("renderer.capture.bitmap")
            #endif
            let bitmap=makeBitmap()
            #if DEBUG
            TimingDiagnostics.shared.end(bitmapWork,values:["revision":Double(request.revision),
                "pixelBytes":Double(bitmap?.pixels.count ?? 0)])
            #endif
            guard let bitmap else{return nil}
            if mustPaint {committedPaintToken=nil}
            paintedScrollPoint=point
            return makeFrame(bitmap:bitmap,measuredIDs:dirty.isEmpty ? Set(entryIDs):dirty,cause:.request)
        }

        /// Paints resource-updated layout at the viewport-compensated offset.
        /// Only changes that occurred during this settlement are re-reported.
        func captureResource(token:Int,point:NSPoint)->HTMLPreviewFrame? {
            let point=bufferPoint(for:point)
            guard let engine,request?.token==token else{return nil}
            // Layout-changing resources are rare and require pixels for the
            // compensated offset immediately. Ordinary source scrolling does
            // not take this full-repaint path.
            scrollAndRender(engine,to:point,forcePaint:true)
            let dirty=drainDirtyIDs()
            if !dirty.isEmpty,!updateGeometry(ids:dirty) {return nil}
            guard let bitmap=makeBitmap() else{return nil}
            if committedPaintToken==token {committedPaintToken=nil}
            paintedScrollPoint=point
            return makeFrame(bitmap:bitmap,measuredIDs:dirty,cause:.resource)
        }

        func resourceTick()->HTMLPreviewFrame? {
            guard let engine,request != nil else{return nil}
            updateResourceClock(engine)
            _=astra_ul_surface_pump(engine)
            let dirty=drainDirtyIDs()
            if astra_ul_surface_pending_resource_count(engine)==0 {
                resourceStarted=nil;delayedImagesReadyAt=nil
            }
            guard !dirty.isEmpty,updateGeometry(ids:dirty),let bitmap=makeBitmap() else{return nil}
            return makeFrame(bitmap:bitmap,measuredIDs:dirty,cause:.resource)
        }
        private func updateResourceClock(_ engine:OpaquePointer) {
            let now=Date()
            if let ready=delayedImagesReadyAt,now>=ready {
                astra_ul_surface_activate_delayed_images(engine);delayedImagesReadyAt=nil
            }
            if let started=resourceStarted,now.timeIntervalSince(started)>imageLoadDelay+10 {
                astra_ul_surface_abandon_pending_resources(engine)
                resourceStarted=nil;delayedImagesReadyAt=nil
            }
        }

        var needsResourceTicks:Bool {
            guard let engine else{return false}
            return astra_ul_surface_pending_resource_count(engine)>0
        }
        private func drainDirtyIDs()->Set<String> {
            guard let engine else{return []}
            var result=Set<String>()
            while astra_ul_surface_dirty_count(engine)>0,let raw=astra_ul_surface_take_dirty_id(engine) {
                result.insert(String(cString:raw));astra_ul_string_free(raw)
            }
            return result
        }
        private func updateGeometry(ids:Set<String>)->Bool {
            guard let engine else{return false}
            var root=AstraULGeometry()
            guard astra_ul_surface_geometry(engine,&root),root.item_count==entryIDs.count else{return false}
            let refreshAll=geometryItems.count != entryIDs.count || geometryItems.map(\.id) != entryIDs
            if refreshAll {
                geometryItems=entryIDs.map{.init(id:$0,y:0,height:0,landmark:nil)}
                exactItemYs=Array(repeating:0,count:entryIDs.count)
                for index in entryIDs.indices {
                    var value=AstraULGeometryItem()
                    guard astra_ul_surface_geometry_item(engine,index,&value) else{return false}
                    exactItemYs[index]=value.y
                    geometryItems[index] = .init(id:entryIDs[index],y:value.y,height:value.height,
                        landmark:value.has_landmark ? value.landmark_y:nil)
                }
            } else {
                // Query the changed box and the following flow boundary. The
                // DOM moves the suffix; mirror that one displacement in the
                // retained coordinates without reconstructing their Ys.
                let changed=entryIDs.indices.filter{ids.contains(entryIDs[$0])}
                for index in changed {
                    var value=AstraULGeometryItem()
                    guard astra_ul_surface_geometry_item(engine,index,&value) else{return false}
                    exactItemYs[index]=value.y
                    let next=index+1
                    let strideDelta=CGFloat(value.height)-geometryItems[index].height
                    var delta:CGFloat=0
                    if next<entryIDs.count {
                        var boundary=AstraULGeometryItem()
                        guard astra_ul_surface_geometry_item(engine,next,&boundary) else{return false}
                        delta=CGFloat(boundary.y)-exactItemYs[next]
                    }
                    let old=geometryItems[index]
                    geometryItems[index] = .init(id:entryIDs[index],y:old.y,height:value.height,
                        landmark:value.has_landmark ? value.landmark_y:nil)
                    if strideDelta != 0,next<geometryItems.count {
                        for suffix in next..<geometryItems.count {
                            let item=geometryItems[suffix]
                            geometryItems[suffix] = .init(id:item.id,y:item.y+strideDelta,
                                height:item.height,landmark:item.landmark)
                        }
                    }
                    if delta != 0 {
                        for suffix in next..<exactItemYs.count {exactItemYs[suffix] += delta}
                        flowDisplacements.append(.init(firstShiftedIndex:next,delta:delta))
                    }
                }
            }
            let estimatedBottom=(geometryItems.last.map{$0.y+$0.height} ?? 32)+32
            guard abs(CGFloat(root.height)-estimatedBottom)<1 else{return false}
            rootWidth=root.width;rootHeight=root.height
            return true
        }
        private func makeFrame(bitmap:HTMLPreviewBitmap,measuredIDs:Set<String>,cause:HTMLPreviewFrame.Cause)->HTMLPreviewFrame? {
            guard let request,let engine else{return nil}
            let displacements=flowDisplacements
            flowDisplacements.removeAll(keepingCapacity:true)
            return HTMLPreviewFrame(token:request.token,revision:request.revision,layoutID:request.layoutID,
                geometry:geometry(),measurements:makeMeasurements(ids:measuredIDs),pixels:bitmap.pixels,
                image:bitmap.image,imageSize:bitmap.size,baseURL:request.baseURL,cause:cause,
                scrollPoint:NSPoint(x:0,y:astra_ul_surface_scroll_y(engine)),
                flowDisplacements:displacements,
                createdDuringViewportGesture:viewportGestureActive,
                resizeAnchorScrollY:resizeAnchorScrollY(engine))
        }
        private func resizeAnchorScrollY(_ engine:OpaquePointer)->CGFloat? {
            var value=0.0
            return astra_ul_surface_resize_anchor_scroll_y(engine,&value) ? CGFloat(value):nil
        }
        func captureResizeAnchor()->Bool {
            guard let engine else{return false}
            return astra_ul_surface_capture_resize_anchor(engine,Double(visibleOrigin))
        }
        func clearResizeAnchor() {
            if let engine {astra_ul_surface_clear_resize_anchor(engine)}
        }
        func resizeAnchorViewportY()->CGFloat? {
            guard let engine else{return nil}
            var value=0.0
            return astra_ul_surface_resize_anchor_viewport_y(engine,&value) ?
                CGFloat(value+astra_ul_surface_scroll_y(engine))-visibleOrigin:nil
        }
        func resizeAnchorTargetViewportY()->CGFloat? {
            guard let engine else{return nil}
            var value=0.0
            return astra_ul_surface_resize_anchor_target_viewport_y(engine,&value) ? CGFloat(value):nil
        }
        private func geometry()->HTMLPreviewGeometry {
            .init(width:rootWidth,height:rootHeight,items:geometryItems)
        }
        private func makeMeasurements(ids:Set<String>)->[PreviewBlockMeasurement] {
            let versions=Dictionary(uniqueKeysWithValues:entries.map{($0.id,$0.contentVersion)})
            let blocks=Dictionary(uniqueKeysWithValues:entries.map{($0.id,$0.blockID)})
            let heights=Dictionary(uniqueKeysWithValues:geometryItems.map{($0.id,$0.height)})
            return ids.compactMap {id -> PreviewBlockMeasurement? in
                guard let block=blocks[id],let version=versions[id],let height=heights[id] else{return nil}
                return PreviewBlockMeasurement(blockID:block,contentVersion:version,stride:height)
            }
        }
        private func inputPaintResult()->HTMLPreviewPaintResult? {
            let dirty=drainDirtyIDs()
            guard dirty.isEmpty else {
                guard updateGeometry(ids:dirty),let bitmap=makeBitmap(),
                      let frame=makeFrame(bitmap:bitmap,measuredIDs:dirty,cause:.resource) else{return nil}
                return HTMLPreviewPaintResult(bitmap:nil,frame:frame,scrollPoint:frame.scrollPoint)
            }
            let scroll=engine.map{NSPoint(x:0,y:astra_ul_surface_scroll_y($0))} ?? .zero
            return HTMLPreviewPaintResult(bitmap:makeBitmap(),frame:nil,scrollPoint:scroll)
        }
        func beginScrollPaint(_ point:NSPoint,token:Int)->HTMLPreviewScrollStep {
            let point=bufferPoint(for:point)
            guard let engine,request?.token==token else{return .ready(nil)}
            if let paintedScrollPoint,
               abs(paintedScrollPoint.x-point.x)<0.01,abs(paintedScrollPoint.y-point.y)<0.01 {
                // A superseded in-flight scroll may have moved the DOM while
                // the retained bitmap still represents this requested point.
                // Restore the DOM coordinate, but the existing pixels are
                // already the correct publication.
                _=astra_ul_surface_scroll(engine,point.x,point.y)
                pendingScrollPoint=nil
                let scroll=NSPoint(x:0,y:astra_ul_surface_scroll_y(engine))
                return .ready(HTMLPreviewPaintResult(bitmap:makeBitmap(),frame:nil,scrollPoint:scroll))
            }
            astra_ul_surface_clear_dirty_pixels(engine)
            guard astra_ul_surface_scroll(engine,point.x,point.y) else {
                paintedScrollPoint=point
                return .ready(inputPaintResult())
            }
            pendingScrollPoint=point
            return .pending
        }
        func continueScrollPaint(token:Int)->HTMLPreviewScrollStep {
            guard let engine,request?.token==token else{return .ready(nil)}
            updateResourceClock(engine)
            // Ultralight applies the pixel shift on one renderer cycle and
            // settles the newly exposed strip on the next. Both operations are
            // viewport-bounded; neither revisits document layout.
            _=astra_ul_surface_render(engine)
            _=astra_ul_surface_render(engine)
            let result=inputPaintResult()
            paintedScrollPoint=pendingScrollPoint
            pendingScrollPoint=nil
            return .ready(result)
        }
        private func scrollAndRender(_ engine:OpaquePointer,to point:NSPoint,forcePaint:Bool=false) {
            let moved=astra_ul_surface_scroll(engine,point.x,point.y)
            guard moved || forcePaint else{return}
            if forcePaint {astra_ul_surface_invalidate(engine)}
            // Ultralight updates DOM scroll metrics in its first cycle but may
            // not repaint the software surface until a later scheduler tick.
            // Do not copy and publish the preceding scroll position. This is a
            // bounded renderer wait, independent of document size.
            var painted=false
            for attempt in 0..<12 {
                painted=astra_ul_surface_render(engine) || painted
                // The first cycle can report the explicit invalidation while
                // only updating DOM scroll metrics. Require a second cycle so
                // the copied surface cannot retain the preceding position.
                if attempt>0,painted {return}
                if attempt<11 {Thread.sleep(forTimeInterval:0.002)}
            }
        }
        func horizontalScroll(_ delta:Int32,point:NSPoint,token:Int)->HTMLPreviewPaintResult? {
            guard let engine,request?.token==token else{return nil}
            astra_ul_surface_horizontal_scroll(engine,delta,Int32(point.x),Int32(point.y))
            guard astra_ul_surface_render(engine) || astra_ul_surface_dirty_count(engine)>0 else{return nil}
            return inputPaintResult()
        }
        func mouse(type:Int32,point:NSPoint,button:Int32,token:Int)
            ->(paint:HTMLPreviewPaintResult?,hoveredCommentID:String?,hasSelection:Bool)? {
            guard let engine,request?.token==token else{return nil}
            astra_ul_surface_mouse(engine,type,Int32(point.x),Int32(point.y),button)
            let painted=astra_ul_surface_render(engine)
            let id:String?
            if let raw=astra_ul_surface_hovered_comment_id(engine) {
                id=String(cString:raw);astra_ul_string_free(raw)
            } else {id=nil}
            // Mouse motion over the same glyph may only change hover state.
            // Avoid copying the surface when neither pixels nor layout changed.
            let changed=painted || astra_ul_surface_dirty_count(engine)>0
            return (changed ? inputPaintResult():nil,id,button==1 && astra_ul_surface_has_selection(engine))
        }
        func clearSelection(token:Int)->HTMLPreviewPaintResult? {
            guard let engine,request?.token==token,astra_ul_surface_has_selection(engine) else{return nil}
            astra_ul_surface_clear_selection(engine)
            _ = astra_ul_surface_render(engine)
            return inputPaintResult()
        }
        func setCommentHover(_ id:String?,token:Int)->HTMLPreviewPaintResult? {
            guard let engine,request?.token==token else{return nil}
            if let id {id.withCString {astra_ul_surface_set_comment_hover(engine,$0)}}
            else {astra_ul_surface_set_comment_hover(engine,nil)}
            _ = astra_ul_surface_render(engine);return inputPaintResult()
        }
        func toggleFirstDetails(token:Int)->HTMLPreviewPaintResult? {
            guard let engine,request?.token==token,astra_ul_surface_toggle_first_details(engine) else{return nil}
            return inputPaintResult()
        }
        func link(at point:NSPoint,token:Int)->(String,NSRect)? {
            guard let engine,request?.token==token,
                  let raw=astra_ul_surface_link_at(engine,point.x,point.y) else{return nil}
            let value=String(cString:raw);astra_ul_string_free(raw)
            var x=Double(point.x),y=Double(point.y),width=0.0,height=0.0
            _=astra_ul_surface_link_rect_at(engine,Double(point.x),Double(point.y),&x,&y,&width,&height)
            return (value,NSRect(x:x,y:y,width:width,height:height))
        }
        func selectedText(token:Int)->String? {
            guard let engine,request?.token==token,let raw=astra_ul_surface_selected_text(engine) else{return nil}
            defer {astra_ul_string_free(raw)};return String(cString:raw)
        }
        func rect(_ selector:String,containing text:String,token:Int)->NSRect? {
            guard let engine,request?.token==token else{return nil}
            var x=0.0,y=0.0,width=0.0,height=0.0
            let found=selector.withCString {selector in text.withCString {text in
                astra_ul_surface_text_rect(engine,selector,text,&x,&y,&width,&height)
            }}
            return found ? NSRect(x:x,y:y,width:width,height:height):nil
        }
        func text(token:Int)->String {
            guard let engine,request?.token==token,let raw=astra_ul_surface_text(engine) else{return ""}
            defer {astra_ul_string_free(raw)};return String(cString:raw)
        }
        func count(_ selector:String,token:Int)->Int {
            guard let engine,request?.token==token else{return 0}
            return selector.withCString{Int(astra_ul_surface_selector_count(engine,$0))}
        }
        private func makeBitmap()->HTMLPreviewBitmap? {
            guard let engine else{return nil}
            let count=astra_ul_surface_pixel_bytes(engine)
            guard count>0 else{return nil}
            // The previous image owns its bytes. Mutating a shared Data
            // copies the entire old surface just before we overwrite it.
            var pixels=Data(count:count)
            var width:UInt32=0,height:UInt32=0,stride:UInt32=0
            let copied=pixels.withUnsafeMutableBytes {bytes in
                astra_ul_surface_copy_pixels(engine,bytes.baseAddress,count,&width,&height,&stride)
            }
            guard copied,let provider=CGDataProvider(data:pixels as CFData) else{return nil}
            let info=CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedFirst.rawValue).union(.byteOrder32Little)
            guard let image=CGImage(width:Int(width),height:Int(height),bitsPerComponent:8,bitsPerPixel:32,
                bytesPerRow:Int(stride),space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:info,
                provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent) else{return nil}
            let scale=max(1,pixelSize.scale)
            return HTMLPreviewBitmap(pixels:pixels,image:image,
                size:NSSize(width:CGFloat(width)/scale,height:CGFloat(height)/scale))
        }
    }

    private final class QueueState {
        /// Foreground presentation is latest-wins. A source edit can replace a
        /// request while its layout or bitmap copy is still queued; checking
        /// this gate on the renderer thread keeps obsolete work from delaying
        /// the next visible revision.
        final class PresentationGate {
            private let lock=NSLock()
            private var token:Int?
            func begin(_ token:Int) {lock.lock();self.token=token;lock.unlock()}
            func cancel(_ token:Int?=nil) {
                lock.lock()
                if token == nil || self.token == token {self.token=nil}
                lock.unlock()
            }
            func isCurrent(_ token:Int)->Bool {
                lock.lock();defer{lock.unlock()};return self.token==token
            }
        }
        private struct ScrollWork {
            let generation:Int
            let token:Int
            let point:NSPoint
            let completion:(HTMLPreviewPaintResult?)->Void
        }
        struct QueuedTask {
            let presentationToken:Int?
            let run:(ThreadState)->Void
            let cancel:()->Void
            var motionButton:Int32?=nil
        }
        struct MeasurementTask {
            let revision:Int
            let run:(ThreadState)->Void
            let cancel:()->Void
        }
        let condition=Worker.shared.condition
        private var tasks=[QueuedTask]()
        private var measurementTasks=[MeasurementTask]()
        private var pendingScroll:ScrollWork?
        private var latestScrollGeneration=0
        let sdkRoot:String,css:String
        let imageLoadDelay:TimeInterval
        var resourceFrame:((HTMLPreviewFrame)->Void)?
        var ready:(()->Void)?
        var isReady=false
        init(sdkRoot:String,css:String,imageLoadDelay:TimeInterval) {
            self.sdkRoot=sdkRoot;self.css=css;self.imageLoadDelay=imageLoadDelay
        }
        // A queue owns one window's DOM, including any pending image loads.
        // Only the worker touches these fields or releases the surface.
        private var renderer:ThreadState?
        private var activeScroll:ScrollWork?
        private var nextScrollTick=Date.distantPast
        private var nextResourceTick=Date.distantPast
        var closed=false

        /// Called under the worker condition. Execute the selected work unlocked.
        func nextWork(now:Date,deadline:inout Date)->(()->Void)? {
            if closed {return {self.renderer=nil}}
            guard let renderer else {
                return {
                    self.renderer=ThreadState(sdkRoot:self.sdkRoot,css:self.css,imageLoadDelay:self.imageLoadDelay)
                    self.condition.lock();self.isReady=true;let callback=self.ready;self.condition.unlock()
                    if let callback {DispatchQueue.main.async(execute:callback)}
                }
            }
            if activeScroll==nil,renderer.needsResourceTicks {
                if now>=nextResourceTick {
                    return {
                        let frame=self.timedResourceTick(renderer)
                        self.nextResourceTick=Date(timeIntervalSinceNow:1/60)
                        if let frame {DispatchQueue.main.async { [weak self] in self?.resourceFrame?(frame) }}
                    }
                }
                deadline=min(deadline,nextResourceTick)
            }
            if !tasks.isEmpty {
                let task=tasks.removeFirst()
                return {task.run(renderer)}
            }
            // Finish a paint already in flight before applying the latest
            // coalesced scroll position for this window.
            if let active=activeScroll {
                guard now>=nextScrollTick else{deadline=min(deadline,nextScrollTick);return nil}
                return {self.continuePaint(active,on:renderer)}
            }
            if let scroll=pendingScroll {
                pendingScroll=nil
                return {
                    switch renderer.beginScrollPaint(scroll.point,token:scroll.token) {
                    case .ready(let result):self.finish(scroll,result:result)
                    case .pending:self.continuePaint(scroll,on:renderer)
                    }
                }
            }
            return nil
        }
        private func continuePaint(_ scroll:ScrollWork,on renderer:ThreadState) {
            switch renderer.continueScrollPaint(token:scroll.token) {
            case .pending:
                activeScroll=scroll;nextScrollTick=Date(timeIntervalSinceNow:1/240)
            case .ready(let result):
                activeScroll=nil;finish(scroll,result:result)
            }
        }
        func nextMeasurement()->MeasurementTask? {
            guard activeScroll==nil,renderer?.needsResourceTicks==false,!measurementTasks.isEmpty else{return nil}
            return measurementTasks.removeFirst()
        }
        func enqueue(_ task:QueuedTask) {
            condition.lock()
            // Only replace adjacent motion. Mouse down/up, selection reads
            // and presentation tasks must keep their order in the queue.
            if let button=task.motionButton,tasks.last?.motionButton==button {
                tasks[tasks.count-1]=task
            } else {tasks.append(task)}
            condition.signal();condition.unlock()
        }
        func enqueueMeasurement(_ task:MeasurementTask) {
            condition.lock();measurementTasks.append(task);condition.signal();condition.unlock()
        }
        /// A visible revision supersedes every queued visible operation and
        /// every background measurement from an older snapshot. Measurement
        /// of the same revision survives viewport presentations: it populates
        /// retained geometry that those presentations consume. Work already
        /// inside Ultralight is bounded and its result is rejected by its
        /// revision/generation gate.
        func beginPresentation(_ token:Int,revision:Int) {
            condition.lock()
            let obsolete=tasks.filter{$0.presentationToken != nil && $0.presentationToken != token}
            tasks.removeAll{$0.presentationToken != nil && $0.presentationToken != token}
            let measurements=measurementTasks.filter{$0.revision != revision}
            measurementTasks.removeAll{$0.revision != revision}
            condition.signal();condition.unlock()
            obsolete.forEach{$0.cancel()};measurements.forEach{$0.cancel()}
        }
        func cancelPresentation(_ token:Int?) {
            condition.lock()
            let obsolete=tasks.filter {task in
                guard let queued=task.presentationToken else{return false}
                return token==nil || queued==token
            }
            tasks.removeAll {task in
                guard let queued=task.presentationToken else{return false}
                return token==nil || queued==token
            }
            condition.signal();condition.unlock()
            obsolete.forEach{$0.cancel()}
        }
        private func timedResourceTick(_ renderer:ThreadState)->HTMLPreviewFrame? {
            #if DEBUG
            let work=TimingDiagnostics.shared.begin("renderer.resource.work")
            defer {TimingDiagnostics.shared.end(work)}
            #endif
            return renderer.resourceTick()
        }
        private func finish(_ work:ScrollWork,result:HTMLPreviewPaintResult?) {
            DispatchQueue.main.async { [weak self] in
                // A resource may finish during any paint. Its measurements
                // belong to the retained layout even if a newer scroll has
                // superseded this bitmap; resource settlement will recapture
                // at the current anchored position before publishing pixels.
                if let frame=result?.frame {self?.resourceFrame?(frame);return}
                guard self?.isCurrentScroll(work.generation) == true else{return}
                work.completion(result)
            }
        }
        func enqueueScroll(token:Int,point:NSPoint,completion:@escaping(HTMLPreviewPaintResult?)->Void) {
            condition.lock()
            latestScrollGeneration += 1
            pendingScroll=ScrollWork(generation:latestScrollGeneration,token:token,point:point,
                completion:completion)
            condition.signal();condition.unlock()
        }
        func cancelScroll() {
            condition.lock()
            latestScrollGeneration += 1
            pendingScroll=nil
            condition.signal();condition.unlock()
        }
        private func isCurrentScroll(_ generation:Int)->Bool {
            condition.lock();defer{condition.unlock()}
            return generation == latestScrollGeneration
        }
    }

    private let queue:QueueState
    private let presentationGate=QueueState.PresentationGate()
    /// Keep Ultralight on one thread. Rotate eligible windows after each
    /// operation, giving visible work priority over background measurement.
    private final class Worker {
        static let shared=Worker()
        let condition=NSCondition()
        private var queues=[QueueState]()
        private var measurer:ThreadState?

        private init() {
            let thread=Thread {self.run()}
            thread.name="Astra HTML renderer";thread.qualityOfService = .userInitiated
            thread.start()
        }
        func add(_ queue:QueueState) {
            condition.lock();queues.append(queue);condition.signal();condition.unlock()
        }
        private func next()->()->Void {
            condition.lock();defer{condition.unlock()}
            while true {
                var deadline=Date.distantFuture
                let now=Date()
                for (index,queue) in queues.enumerated() {
                    if let work=queue.nextWork(now:now,deadline:&deadline) {
                        queues.remove(at:index)
                        if !queue.closed {queues.append(queue)}
                        return work
                    }
                }
                for (index,queue) in queues.enumerated() {
                    if let measurement=queue.nextMeasurement() {
                        queues.append(queues.remove(at:index))
                        // Measurement never owns a visible presentation.
                        return {
                            if self.measurer==nil {
                                self.measurer=ThreadState(sdkRoot:queue.sdkRoot,css:queue.css,
                                    imageLoadDelay:0,rendersAhead:false)
                            }
                            measurement.run(self.measurer!)
                        }
                    }
                }
                if deadline == .distantFuture {condition.wait()}
                else {_ = condition.wait(until:deadline)}
            }
        }
        private func run() {
            while true {autoreleasepool(invoking:next())}
        }
    }

    init(sdkRoot:String,css:String,imageLoadDelay:TimeInterval) {
        queue=QueueState(sdkRoot:sdkRoot,css:css,imageLoadDelay:imageLoadDelay)
        Worker.shared.add(queue)
    }
    deinit {
        queue.condition.lock();queue.closed=true;queue.condition.signal();queue.condition.unlock()
    }
    var ready:(()->Void)? {
        get{queue.condition.lock();defer{queue.condition.unlock()};return queue.ready}
        set {
            queue.condition.lock();queue.ready=newValue;let callNow=queue.isReady;queue.condition.unlock()
            if callNow,let newValue {DispatchQueue.main.async(execute:newValue)}
        }
    }
    var resourceFrame:((HTMLPreviewFrame)->Void)? {get{queue.resourceFrame} set{queue.resourceFrame=newValue}}
    func async(motionButton:Int32?=nil,_ task:@escaping(ThreadState)->Void) {
        queue.enqueue(.init(presentationToken:nil,run:task,cancel:{},motionButton:motionButton))
    }
    func asyncMeasured(_ name:String,revision:Int,token:Int,_ task:@escaping(ThreadState)->Void) {
        #if DEBUG
        let wait=TimingDiagnostics.shared.begin(name+".queue")
        let depth=1
        let run:(ThreadState)->Void = {state in
            TimingDiagnostics.shared.end(wait,values:["revision":Double(revision),"token":Double(token),
                "queueDepth":Double(depth)])
            let work=TimingDiagnostics.shared.begin(name+".work")
            task(state)
            TimingDiagnostics.shared.end(work,values:["revision":Double(revision),"token":Double(token)])
        }
        queue.enqueue(.init(presentationToken:token,run:run,cancel:{
            TimingDiagnostics.shared.end(wait,values:["revision":Double(revision),
                "token":Double(token),"cancelled":1])
        }))
        #else
        queue.enqueue(.init(presentationToken:token,run:task,cancel:{}))
        #endif
    }
    func beginPresentation(token:Int,revision:Int) {
        presentationGate.begin(token);queue.beginPresentation(token,revision:revision)
    }
    func cancelPresentation(token:Int?=nil) {
        presentationGate.cancel(token);queue.cancelPresentation(token)
    }
    func isCurrentPresentation(token:Int)->Bool {presentationGate.isCurrent(token)}
    func asyncMeasurement(_ task:@escaping(ThreadState)->Void) {
        queue.enqueueMeasurement(.init(revision:-1,run:task,cancel:{}))
    }
    func asyncMeasurementMeasured(revision:Int,token:Int,_ task:@escaping(ThreadState)->Void) {
        #if DEBUG
        let wait=TimingDiagnostics.shared.begin("renderer.measurement.queue")
        let depth=1
        let run:(ThreadState)->Void = {state in
            TimingDiagnostics.shared.end(wait,values:["revision":Double(revision),"token":Double(token),
                "queueDepth":Double(depth)])
            let work=TimingDiagnostics.shared.begin("renderer.measurement.work")
            task(state)
            TimingDiagnostics.shared.end(work,values:["revision":Double(revision),"token":Double(token)])
        }
        queue.enqueueMeasurement(.init(revision:revision,run:run,cancel:{
            TimingDiagnostics.shared.end(wait,values:["revision":Double(revision),
                "token":Double(token),"cancelled":1])
        }))
        #else
        queue.enqueueMeasurement(.init(revision:revision,run:task,cancel:{}))
        #endif
    }
    func scroll(token:Int,point:NSPoint,completion:@escaping(HTMLPreviewPaintResult?)->Void) {
        queue.enqueueScroll(token:token,point:point,completion:completion)
    }
    func cancelScroll() {queue.cancelScroll()}
    func sync<T>(_ task:@escaping(ThreadState)->T)->T {
        let semaphore=DispatchSemaphore(value:0);var result:T!
        async {state in result=task(state);semaphore.signal()};semaphore.wait();return result
    }
}

/// Ultralight accepts integer pixel distances. Preserve subpixel motion
/// between events at the same hit point, including across display updates.
private struct HorizontalWheel {
    private var target:NSPoint?
    private var remainder:CGFloat=0

    mutating func pixels(_ delta:CGFloat,precise:Bool,line:CGFloat,at point:NSPoint)->Int32 {
        if target != point {target=point;remainder=0}
        let distance=remainder + delta * (precise ? 1:line)
        guard distance.isFinite else{return 0}
        if distance>=CGFloat(Int32.max) {remainder=0;return .max}
        if distance<=CGFloat(Int32.min) {remainder=0;return .min}
        let whole=Int32(distance)
        remainder=distance-CGFloat(whole)
        return whole
    }
}

/// AppKit display and input forwarding only. It owns no Ultralight object.
@MainActor public final class HTMLPreviewView:NSView {
    public var verticalWheel:((NSEvent)->Void)?
    public var horizontalLineScroll:()->CGFloat={10}
    public var openLink:((String,NSRect)->Void)?
    public var describeLink:((String) async -> (text:String,clickable:Bool)?)?
    private var hoverTask:Task<Void,Never>?
    private var annotation:NSTextField?
    private var pointing=false
    private var hoverGeneration=0
    private var hoveredLink:(value:String,rect:NSRect)?
    public var engineReady:(()->Void)?
    public var resourceFrame:((HTMLPreviewFrame)->Void)?
    public var scrollApplied:((NSPoint)->Void)?
    public var textSelected:(()->Void)?
    private var selectionGeneration=0
    private var mayHaveSelection=false
    public var commentHovered:((String?)->Void)?
    public private(set) var isEngineReady=false
    public private(set) var hasUncommittedPresentation=false
    private let renderer:HTMLRendererExecutor
    private var image:CGImage?
    private var imageSize:NSSize = .zero
    private var imageOffsetY:CGFloat=0
    private var frameAlignmentOffsetY:CGFloat=0
    private var pixels=Data()
    private var committedToken:Int?
    private var committedGeometry:HTMLPreviewGeometry?
    private var requestedRevisions=[Int:Int]()
    private var scrollGeneration=0
    private var viewportSize:NSSize = .zero
    private var desiredScrollPoint:NSPoint = .zero
    private var lastScrollTime:TimeInterval?
    private var bufferedOrigin:CGFloat=0
    private var renderAheadPending=false
    public var paintedSize:NSSize {imageSize}
    #if DEBUG
    public private(set) var debugRenderAheadHits=0
    public private(set) var debugRenderAheadPaints=0
    public var debugPixelBytes:Int {pixels.count}
    #endif
    private var horizontalGesture:Bool?
    private var horizontalWheel=HorizontalWheel()
    private var pendingHorizontal:(token:Int,point:NSPoint,delta:Int32)?
    private var horizontalScheduled=false
    private var horizontalInFlight=0
    private var axisReset:DispatchWorkItem?
    private static let imageLoadDelay:TimeInterval = {
        if let value=ProcessInfo.processInfo.environment["ASTRA_IMAGE_LOAD_DELAY_SECONDS"].flatMap(Double.init) {
            return max(0,value)
        }
        #if DEBUG
        let delayedChecks=["--integration-height-stability","--integration-delayed-image-stability",
            "--integration-delayed-image-bottom","--integration-delayed-image-bottom-untouched"]
        if delayedChecks.contains(where:CommandLine.arguments.contains) {return 5}
        #endif
        return 0
    }()
    #if DEBUG
    public private(set) var debugPaintedBitmapTop:CGFloat?
    public var debugScrollPublished:((NSPoint)->Void)?
    public var debugScrollSettled:((NSPoint)->Void)?
    public var debugDidDraw:(()->Void)?
    public private(set) var debugHorizontalBatches=0
    public private(set) var debugHorizontalPaints=0
    public func debugHorizontalWheel(_ delta:CGFloat,precise:Bool,at point:NSPoint) {
        scrollHorizontal(delta,precise:precise,at:point)
    }
    private var debugFailsNextPresentation=false
    #endif

    public override var isFlipped:Bool {true}
    public override var acceptsFirstResponder:Bool {true}
    public override init(frame:NSRect) {
        renderer=HTMLRendererExecutor(sdkRoot:Self.sdkRoot.path,css:HTMLPreviewResources.stylesheet,
            imageLoadDelay:Self.imageLoadDelay)
        super.init(frame:frame);wantsLayer=true;setAccessibilityLabel("Markdown preview")
        addTrackingArea(NSTrackingArea(rect:.zero,
            options:[.mouseMoved,.mouseEnteredAndExited,.activeInKeyWindow,.inVisibleRect],
            owner:self,userInfo:nil))
        renderer.ready={ [weak self] in guard let self else{return};self.isEngineReady=true;self.engineReady?() }
        renderer.resourceFrame={ [weak self] frame in self?.resourceFrame?(frame) }
    }
    required init?(coder:NSCoder) {fatalError()}
    deinit {renderer.ready=nil;renderer.resourceFrame=nil}

    private static var sdkRoot:URL {
        if let value=ProcessInfo.processInfo.environment["ASTRA_ULTRALIGHT_SDK"] {return URL(fileURLWithPath:value)}
        if let resources=Bundle.main.resourceURL?.appendingPathComponent("Ultralight"),
           FileManager.default.fileExists(atPath:resources.appendingPathComponent("resources/icudt67l.dat").path) {return resources}
        let vendor=URL(fileURLWithPath:FileManager.default.currentDirectoryPath).appendingPathComponent("Vendor/Ultralight")
        precondition(FileManager.default.fileExists(atPath:vendor.appendingPathComponent("resources/icudt67l.dat").path),
            "Ultralight runtime not found; bundle the runtime or set ASTRA_ULTRALIGHT_SDK")
        return vendor
    }

    public func requestLayout(_ request:HTMLPreviewRenderRequest,completion:@escaping(HTMLPreviewLayout?)->Void) {
        horizontalWheel=HorizontalWheel()
        pendingHorizontal=nil
        viewportSize=request.viewportSize
        lastScrollTime=nil
        renderAheadPending=false
        #if DEBUG
        if debugFailsNextPresentation {debugFailsNextPresentation=false;completion(nil);return}
        #endif
        hasUncommittedPresentation=true
        requestedRevisions[request.token]=request.revision
        let executor=renderer
        executor.beginPresentation(token:request.token,revision:request.revision)
        executor.asyncMeasured("renderer.layout",revision:request.revision,token:request.token) {state in
            guard executor.isCurrentPresentation(token:request.token) else {
                deliverOnMainRunLoop {completion(nil)};return
            }
            let candidate=state.layout(request)
            let layout=executor.isCurrentPresentation(token:request.token) ? candidate:nil
            #if DEBUG
            let callback=TimingDiagnostics.shared.begin("renderer.layout.callback")
            #endif
            deliverOnMainRunLoop {
                #if DEBUG
                TimingDiagnostics.shared.end(callback,values:["revision":Double(request.revision),
                    "token":Double(request.token)])
                #endif
                completion(layout)
            }
        }
    }
    /// Measures a bounded, non-visible HTML window on the renderer thread.
    /// Foreground presentation and scroll work always run first.
    public func requestMeasurements(_ request:HTMLPreviewRenderRequest,
        completion:@escaping(HTMLPreviewLayout?)->Void) {
        renderer.asyncMeasurementMeasured(revision:request.revision,token:request.token) {state in
            let layout=state.layout(request)
            deliverOnMainRunLoop {completion(layout)}
        }
    }
    public func capture(token:Int,scrollPoint:NSPoint,completion:@escaping(HTMLPreviewFrame?)->Void) {
        let revision=requestedRevisions[token] ?? -1
        let executor=renderer
        executor.asyncMeasured("renderer.capture",revision:revision,token:token) {state in
            guard executor.isCurrentPresentation(token:token) else {
                deliverOnMainRunLoop {completion(nil)};return
            }
            let candidate=state.capture(token:token,point:scrollPoint)
            let frame=executor.isCurrentPresentation(token:token) ? candidate:nil
            #if DEBUG
            let callback=TimingDiagnostics.shared.begin("renderer.capture.callback")
            #endif
            deliverOnMainRunLoop {
                #if DEBUG
                TimingDiagnostics.shared.end(callback,values:["revision":Double(revision),"token":Double(token)])
                #endif
                completion(frame)
            }
        }
    }
    public func captureResource(token:Int,scrollPoint:NSPoint,completion:@escaping(HTMLPreviewFrame?)->Void) {
        let revision=requestedRevisions[token] ?? -1
        let executor=renderer
        executor.asyncMeasured("renderer.resourceCapture",revision:revision,token:token) {state in
            guard executor.isCurrentPresentation(token:token) else {
                deliverOnMainRunLoop {completion(nil)};return
            }
            let candidate=state.captureResource(token:token,point:scrollPoint)
            let frame=executor.isCurrentPresentation(token:token) ? candidate:nil
            deliverOnMainRunLoop {completion(frame)}
        }
    }
    /// Abandons queued layout/capture work without touching the committed
    /// bitmap. Any renderer operation already in flight may finish, but its
    /// result can no longer be published.
    public func cancelPresentation(token:Int?=nil) {
        renderer.cancelPresentation(token:token)
        hasUncommittedPresentation=false
    }
    public func beginViewportGesture() {renderer.async{$0.viewportGestureActive=true}}
    public func endViewportGesture() {renderer.async{$0.viewportGestureActive=false}}
    public func captureResizeAnchor(at origin:CGFloat)->Bool {renderer.sync{$0.visibleOrigin=origin;return $0.captureResizeAnchor()}}
    public func clearResizeAnchor() {renderer.async{$0.clearResizeAnchor()}}
    public func resizeAnchorViewportY()->CGFloat? {renderer.sync{$0.resizeAnchorViewportY()}}
    public func resizeAnchorTargetViewportY()->CGFloat? {renderer.sync{$0.resizeAnchorTargetViewportY()}}
    public func publish(_ frame:HTMLPreviewFrame,preservePixels:Bool=false,
        preservedImageOffsetY:CGFloat=0) {
        if preservePixels {imageOffsetY=preservedImageOffsetY;bufferedOrigin=frame.scrollPoint.y+imageOffsetY}
        else {pixels=frame.pixels;image=frame.image;imageSize=frame.imageSize;imageOffsetY=0;bufferedOrigin=frame.scrollPoint.y}
        if committedToken != frame.token {clearLinkHover()}
        committedToken=frame.token;committedGeometry=frame.geometry;hasUncommittedPresentation=false;needsDisplay=true
        requestedRevisions=requestedRevisions.filter{$0.key>=frame.token}
    }
    /// NSView may quantize a large frame origin to the backing grid. Keep that
    /// implementation detail out of document coordinates by applying the
    /// exact remainder to the bitmap inside the view.
    public func alignBitmap(toFrameOrigin origin:CGFloat) {
        frameAlignmentOffsetY=origin-frame.minY
        needsDisplay=true
    }
    public var frameAlignedOffsetY:CGFloat {frameAlignmentOffsetY}
    public var paintedOffsetY:CGFloat {imageOffsetY+frameAlignmentOffsetY}
    public func discard() {hasUncommittedPresentation=false}
    public func geometry()->HTMLPreviewGeometry? {committedGeometry}
    public func elementRect(_ selector:String,containing text:String="")->NSRect? {
        guard let token=committedToken,!hasUncommittedPresentation else{return nil}
        return renderer.sync{$0.rect(selector,containing:text,token:token)}
    }
    public func didPresentViewport(at point:NSPoint) {
        if desiredScrollPoint != point {clearLinkHover()}
        desiredScrollPoint=point
        #if DEBUG
        let top=point.y-bufferedOrigin
        if top >= -1 && top+viewportSize.height<=imageSize.height+1 {
            debugScrollPublished?(point)
            debugScrollSettled?(point)
        }
        #endif
    }
    /// Cached pixels move synchronously; refill only as the viewport approaches
    /// either edge. One in-flight refill coalesces input to the latest position.
    public func scroll(to point:NSPoint) {
        let delta=point.y-desiredScrollPoint.y
        let now=ProcessInfo.processInfo.systemUptime
        let elapsed=lastScrollTime.map{now-$0}
        if delta != 0 {lastScrollTime=now}
        desiredScrollPoint=point
        guard let token=committedToken,!hasUncommittedPresentation else{return}
        let height=max(1,viewportSize.height)
        let top=point.y-bufferedOrigin,bottom=imageSize.height-top-height
        let covered=image != nil && top>=0 && bottom>=0
        #if DEBUG
        if covered {debugRenderAheadHits += 1;debugScrollPublished?(point)}
        #endif
        // Keep the three-viewport buffer. At high speed, start its refill
        // earlier on the leading edge, leaving time for a slow paint.
        let lead:CGFloat
        if let elapsed,elapsed>0,elapsed<0.05 {
            lead=min(height*0.8,max(height/2,abs(delta)*0.065/CGFloat(elapsed)))
        } else {lead=height/2}
        let needsBefore=bufferedOrigin>0 && top<(delta<0 ? lead:height/2)
        let atEnd=bufferedOrigin+imageSize.height >= (committedGeometry?.height ?? .greatestFiniteMagnitude)-1
        let needsAfter = !atEnd && bottom<(delta>0 ? lead:height/2)
        guard !covered || needsBefore || needsAfter else {
            #if DEBUG
            debugScrollSettled?(point)
            #endif
            return
        }
        guard !renderAheadPending else{return}
        renderAheadPending=true
        scrollGeneration += 1
        let generation=scrollGeneration
        renderer.scroll(token:token,point:point) { [weak self] result in
            guard let self,self.scrollGeneration==generation else{return}
            self.renderAheadPending=false
            self.publish(result,token:token)
            #if DEBUG
            if result?.bitmap != nil {
                self.debugRenderAheadPaints += 1
                self.didPresentViewport(at:self.desiredScrollPoint)
            }
            #endif
            if result != nil,self.committedToken==token {self.scroll(to:self.desiredScrollPoint)}
        }
    }
    public func cancelPendingScroll() {
        scrollGeneration += 1
        renderAheadPending=false
        renderer.cancelScroll()
    }
    private func publish(_ result:HTMLPreviewPaintResult?,token:Int) {
        guard committedToken==token,!hasUncommittedPresentation,let result else{return}
        if let frame=result.frame {resourceFrame?(frame);return}
        guard let bitmap=result.bitmap else{return}
        pixels=bitmap.pixels;image=bitmap.image;imageSize=bitmap.size;imageOffsetY=0
        bufferedOrigin=result.scrollPoint.y
        scrollApplied?(result.scrollPoint)
        needsDisplay=true
    }

    public override func draw(_ dirtyRect:NSRect) {
        NSColor.textBackgroundColor.setFill();dirtyRect.fill()
        guard let image,let context=NSGraphicsContext.current?.cgContext else{return}
        context.saveGState();context.translateBy(x:0,y:paintedOffsetY);let translationY=imageSize.height
        #if DEBUG
        debugPaintedBitmapTop=paintedOffsetY
        debugDidDraw?()
        #endif
        context.translateBy(x:0,y:translationY);context.scaleBy(x:1,y:-1)
        context.interpolationQuality = .none;context.draw(image,in:NSRect(origin:.zero,size:imageSize));context.restoreGState()
    }

    #if DEBUG
    public func debugFailNextPresentation() {debugFailsNextPresentation=true}
    public func debugToggleFirstDetails() {
        guard let token=committedToken,!hasUncommittedPresentation else{return}
        renderer.async { [weak self] state in
            let result=state.toggleFirstDetails(token:token)
            DispatchQueue.main.async {self?.publish(result,token:token)}
        }
    }
    public var debugText:String {
        guard let token=committedToken,!hasUncommittedPresentation else{return ""}
        return renderer.sync{$0.text(token:token)}
    }
    public var debugLastForcedPaintRevision:Int? {renderer.sync{$0.lastForcedPaintRevision}}
    public var debugSelectedText:String {
        guard let token=committedToken else{return ""}
        return renderer.sync{$0.selectedText(token:token) ?? ""}
    }
    @objc public var benchmarkVisibleText:String {debugText}
    public func debugCount(_ selector:String)->Int {
        guard let token=committedToken,!hasUncommittedPresentation else{return 0}
        return renderer.sync{$0.count(selector,token:token)}
    }
    public func debugRect(_ selector:String,containing text:String="")->NSRect? {elementRect(selector,containing:text)}
    #endif

    private func flushHorizontal() {
        guard let input=pendingHorizontal else{return}
        pendingHorizontal=nil
        horizontalInFlight += 1
        renderer.async { [weak self] state in
            let result=state.horizontalScroll(input.delta,point:input.point,token:input.token)
            DispatchQueue.main.async {
                guard let self else{return}
                if let result {self.publish(result,token:input.token)}
                #if DEBUG
                self.debugHorizontalBatches += 1
                if result != nil {self.debugHorizontalPaints += 1}
                #endif
                self.horizontalInFlight -= 1
                if self.horizontalInFlight==0 {self.flushHorizontal()}
            }
        }
    }
    private func scrollHorizontal(_ distance:CGFloat,precise:Bool,at location:NSPoint) {
        guard let token=committedToken,!hasUncommittedPresentation,distance != 0 else{return}
        let point=NSPoint(x:location.x.rounded(.towardZero),y:location.y.rounded(.towardZero))
        let delta=horizontalWheel.pixels(distance,precise:precise,line:horizontalLineScroll(),at:point)
        guard delta != 0 else{return}
        // Never merge across a hit target or reversal. At an overflow edge
        // the first movement can be clamped, so opposite deltas do not cancel.
        if let pending=pendingHorizontal,pending.token==token,pending.point==point,
           (pending.delta>0)==(delta>0),!pending.delta.addingReportingOverflow(delta).overflow {
            pendingHorizontal?.delta += delta
        } else {
            flushHorizontal()
            pendingHorizontal=(token,point,delta)
        }
        // While a paint is in flight, accumulate further motion for its
        // completion rather than queueing a surface copy for every event.
        guard horizontalInFlight==0,!horizontalScheduled else{return}
        horizontalScheduled=true
        deliverOnMainRunLoop { [weak self] in
            guard let self else{return}
            self.horizontalScheduled=false
            if self.horizontalInFlight==0 {self.flushHorizontal()}
        }
    }
    public override func scrollWheel(with event:NSEvent) {
        clearLinkHover()
        axisReset?.cancel();axisReset=nil
        if event.phase.contains(.began) {horizontalGesture=nil;horizontalWheel=HorizontalWheel()}
        let phased = !event.phase.isEmpty || !event.momentumPhase.isEmpty
        if phased,horizontalGesture==nil,event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 {
            horizontalGesture=abs(event.scrollingDeltaX)>abs(event.scrollingDeltaY)
        }
        if horizontalGesture ?? (abs(event.scrollingDeltaX)>abs(event.scrollingDeltaY)) {
            scrollHorizontal(event.scrollingDeltaX,precise:event.hasPreciseScrollingDeltas,
                at:convert(event.locationInWindow,from:nil))
        } else {
            flushHorizontal()
            horizontalWheel=HorizontalWheel()
            verticalWheel?(event)
        }
        if event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) ||
            event.phase.contains(.cancelled) || !phased {horizontalGesture=nil}
        else if event.phase.contains(.ended) {
            let reset=DispatchWorkItem { [weak self] in self?.horizontalGesture=nil }
            axisReset=reset;DispatchQueue.main.asyncAfter(deadline:.now()+0.15,execute:reset)
        }
    }
    private func fireMouse(_ event:NSEvent,type:Int32,button:Int32) {
        flushHorizontal()
        guard let token=committedToken,!hasUncommittedPresentation else{return}
        let point=convert(event.locationInWindow,from:nil)
        let offset=paintedOffsetY,hit=NSPoint(x:point.x,y:point.y-offset)
        let hover=event.type == .mouseMoved && describeLink != nil
        let generation=hoverGeneration
        let selectionID=selectionGeneration
        if button==1 {mayHaveSelection=true}
        renderer.async(motionButton:type==0 ? button:nil) { [weak self] state in
            let result=state.mouse(type:type,point:hit,button:button,token:token)
            let link=hover ? state.link(at:hit,token:token):nil
            DispatchQueue.main.async {
                guard let self,let result,self.committedToken==token else{return}
                if let paint=result.paint {self.publish(paint,token:token)}
                if result.hasSelection,self.selectionGeneration==selectionID {self.textSelected?()}
                self.commentHovered?(result.hoveredCommentID)
                if hover,self.hoverGeneration==generation,!self.hasUncommittedPresentation {
                    self.updateLinkHover(link.map{($0.0,$0.1.offsetBy(dx:0,dy:offset))},at:point)
                }
            }
        }
    }
    public func clearSelection() {
        guard mayHaveSelection,let token=committedToken else{return}
        mayHaveSelection=false
        // Ignore mouse callbacks still in flight when the source took the selection.
        selectionGeneration += 1
        renderer.async { [weak self] state in
            guard let paint=state.clearSelection(token:token) else{return}
            DispatchQueue.main.async {self?.publish(paint,token:token)}
        }
    }
    public func setHoveredCommentID(_ id:String?) {
        guard let token=committedToken,!hasUncommittedPresentation else{return}
        renderer.async { [weak self] state in
            let result=state.setCommentHover(id,token:token)
            DispatchQueue.main.async {self?.publish(result,token:token)}
        }
    }
    private func clearLinkHover() {
        hoverGeneration &+= 1
        resetAnnotation()
    }
    private func resetAnnotation() {
        hoveredLink=nil
        hoverTask?.cancel();hoverTask=nil
        annotation?.removeFromSuperview();annotation=nil
        if pointing {NSCursor.arrow.set();pointing=false}
    }
    private func hitLink(_ point:NSPoint,completion:@escaping (String,NSRect)->Void) {
        guard let token=committedToken,!hasUncommittedPresentation else{return}
        let offset=paintedOffsetY
        let hit=NSPoint(x:point.x,y:point.y-offset)
        renderer.async { [weak self] state in
            let link=state.link(at:hit,token:token)
            DispatchQueue.main.async {
                guard let self,let (value,anchor)=link,self.committedToken==token,
                      !self.hasUncommittedPresentation else{return}
                completion(value,anchor.offsetBy(dx:0,dy:offset))
            }
        }
    }
    private final class LinkAnnotation:NSTextField {
        override func hitTest(_ point:NSPoint)->NSView? {nil}
    }
    private func showAnnotation(_ text:String,at point:NSPoint,clickable:Bool) {
        let label=LinkAnnotation(labelWithString:"  "+text+"  ")
        label.font = .systemFont(ofSize:12,weight:.medium)
        label.textColor=clickable ? .labelColor:.systemOrange
        label.lineBreakMode = .byTruncatingMiddle
        label.wantsLayer=true;label.layer?.cornerRadius=5
        label.drawsBackground=true;label.backgroundColor = .windowBackgroundColor
        label.layer?.borderWidth=1;label.layer?.borderColor=NSColor.separatorColor.cgColor
        label.sizeToFit()
        let visible=visibleRect,width=min(label.frame.width,visible.width),height=label.frame.height+4
        let y=point.y+18+height<=visible.maxY ? point.y+18:point.y-height-8
        label.frame=NSRect(x:max(visible.minX,min(point.x,visible.maxX-width)),y:y,width:width,height:height)
        addSubview(label);annotation=label
    }
    #if DEBUG
    public var debugAnnotation:String? {
        guard let annotation,visibleRect.contains(annotation.frame),!annotation.isHiddenOrHasHiddenAncestor else{return nil}
        return annotation.stringValue
    }
    #endif
    private func updateLinkHover(_ link:(value:String,rect:NSRect)?,at point:NSPoint) {
        // Motion is coalesced on the renderer thread. Keep the same hint and
        // pending file lookup while the pointer moves within a single link.
        guard hoveredLink?.value != link?.value || hoveredLink?.rect != link?.rect else{return}
        resetAnnotation()
        guard let link else{return}
        hoveredLink=link
        hoverTask=Task { [weak self] in
            guard let info=await self?.describeLink?(link.value),!Task.isCancelled,let self else{return}
            if info.clickable {NSCursor.pointingHand.set();self.pointing=true}
            self.showAnnotation(info.text,at:point,clickable:info.clickable)
        }
    }
    public override func mouseMoved(with event:NSEvent) {fireMouse(event,type:0,button:0)}
    public override func mouseExited(with event:NSEvent) {clearLinkHover();fireMouse(event,type:0,button:0)}
    public override func mouseDragged(with event:NSEvent) {clearLinkHover();fireMouse(event,type:0,button:1)}
    public override func mouseDown(with event:NSEvent) {clearLinkHover();window?.makeFirstResponder(self);fireMouse(event,type:1,button:1)}
    public override func mouseUp(with event:NSEvent) {
        fireMouse(event,type:2,button:1)
        activateLink(at:convert(event.locationInWindow,from:nil))
    }
    private func activateLink(at point:NSPoint) {
        clearLinkHover()
        hitLink(point) { [weak self] value,rect in self?.openLink?(value,rect) }
    }
    public override func rightMouseDown(with event:NSEvent) {
        fireMouse(event,type:1,button:3);NSMenu.popUpContextMenu(menu(for:event) ?? NSMenu(),with:event,for:self)
    }
    public override func rightMouseUp(with event:NSEvent) {fireMouse(event,type:2,button:3)}
    public override func menu(for event:NSEvent)->NSMenu? {
        let menu=NSMenu(),copy=NSMenuItem(title:"Copy",action:#selector(NSText.copy(_:)),keyEquivalent:"")
        copy.target=self;menu.addItem(copy);return menu
    }
    @objc(copy:) private func copySelection(_ sender:Any?) {
        guard let token=committedToken,!hasUncommittedPresentation else{return}
        renderer.async {state in
            let value=state.selectedText(token:token)
            DispatchQueue.main.async {
                guard let value,!value.isEmpty else{return}
                NSPasteboard.general.clearContents();NSPasteboard.general.setString(value,forType:.string)
            }
        }
    }
}
