import AppKit
import MarkdownCore

struct MarkdownFile {
    let text:String
    let encoding:String.Encoding
    let bom:[UInt8]

    init(_ data:Data) throws {
        if data.starts(with:[0xff,0xfe]) {
            encoding = .utf16LittleEndian; bom=[0xff,0xfe]
        } else if data.starts(with:[0xfe,0xff]) {
            encoding = .utf16BigEndian; bom=[0xfe,0xff]
        } else {
            encoding = .utf8; bom=data.starts(with:[0xef,0xbb,0xbf]) ? [0xef,0xbb,0xbf]:[]
        }
        let bytes=data.dropFirst(bom.count)
        guard (encoding == .utf8 || bytes.count.isMultiple(of:2)),
              let value=String(data:bytes,encoding:encoding) else {
            throw CocoaError(.fileReadInapplicableStringEncoding,
                userInfo:[NSLocalizedDescriptionKey:"The document must use UTF-8 or UTF-16 encoding."])
        }
        text=value
    }

    // Work in UTF-16 coordinates like TextKit. Never split a surrogate pair,
    // even when two different emoji share their leading surrogate.
    func difference(from source:TextRope)->(SourceEdit,String)? {
        let new=Array(text.utf16)
        let old=source.units(in:NSRange(location:0,length:source.count))
        var start=0, end=old.count, next=new.count
        while start<min(end,next),old[start]==new[start] {start+=1}
        if start==end && start==next {return nil}
        if start>0,UTF16.isLeadSurrogate(old[start-1]) {start-=1}
        while end>start,next>start,old[end-1]==new[next-1] {end-=1;next-=1}
        if end<old.count,UTF16.isTrailSurrogate(old[end]) {end+=1;next+=1}
        return (SourceEdit(range:NSRange(location:start,length:end-start),insertedLength:next-start),
                String(decoding:new[start..<next],as:UTF16.self))
    }
}

enum DiskVersion:Equatable {
    case missing
    case bytes(Data)

    static func read(_ url:URL) throws -> DiskVersion {
        do {return .bytes(try Data(contentsOf:url))}
        catch CocoaError.fileReadNoSuchFile {return .missing}
    }
}

struct DiskUpdate {
    let version:DiskVersion
    let date:Date?
    let unchanged:Bool
    let length:Int?
    let file:MarkdownFile?
    let difference:(SourceEdit,String)?

    init(url:URL,base:DiskVersion?,source:TextRope,force:Bool) throws {
        version=try DiskVersion.read(url)
        date=(try? url.resourceValues(forKeys:[.contentModificationDateKey]))?.contentModificationDate
        unchanged = !force && version==base
        if case .bytes(let data)=version,!unchanged {
            file=try? MarkdownFile(data)
            difference=file?.difference(from:source)
        } else {file=nil;difference=nil}
        length=file?.text.utf16.count
    }
}

// File descriptors follow inodes. Reopen the path after rename/delete so that
// editors using atomic replacement and ordinary in-place writers both work.
@MainActor final class DiskWatch {
    private var events:DispatchSourceFileSystemObject?
    private var pending:DispatchWorkItem?
    private var generation=0
    private let queue=DispatchQueue(label:"Markato.disk",qos:.utility)
    private(set) var url:URL?
    var changed:(()->Void)?

    deinit {events?.cancel();pending?.cancel()}

    func observe(_ url:URL?) {
        invalidate()
        events?.cancel();events=nil
        self.url=url
        guard let url else{return}
        let fd=open(url.path,O_EVTONLY)
        guard fd>=0 else{return}
        let stream=DispatchSource.makeFileSystemObjectSource(fileDescriptor:fd,
            eventMask:[.write,.extend,.rename,.delete,.revoke,.attrib],queue:.main)
        stream.setCancelHandler {close(fd)}
        stream.setEventHandler { [weak self] in
            guard let self,let events=self.events else{return}
            if !events.data.intersection([.rename,.delete,.revoke]).isEmpty {self.observe(url)}
            self.changed?()
        }
        events=stream
        stream.resume()
    }

    func invalidate() {
        generation+=1
        pending?.cancel();pending=nil
    }

    func check(presenter:NSFilePresenter,base:DiskVersion?,source:TextRope,force:Bool,
               completion:@escaping (DiskUpdate?)->Void) {
        guard let url else{return}
        if events==nil {observe(url)}
        invalidate()
        let ticket=generation
        let coordinator=NSFileCoordinator(filePresenter:presenter)
        let work=DispatchWorkItem { [weak self] in
            var result:DiskUpdate?
            var error:NSError?
            coordinator.coordinate(readingItemAt:url,options:.withoutChanges,error:&error) { path in
                result=try? DiskUpdate(url:path,base:base,source:source,force:force)
            }
            DispatchQueue.main.async { [weak self, result] in
                guard let self,self.generation==ticket else{return}
                self.pending=nil
                completion(result)
                if self.events==nil {
                    DispatchQueue.main.asyncAfter(deadline:.now()+1) { [weak self] in
                        guard let self,self.generation==ticket else{return}
                        self.changed?()
                    }
                }
            }
        }
        pending=work
        queue.asyncAfter(deadline:.now()+(force ? 0:0.15),execute:work)
    }
}
