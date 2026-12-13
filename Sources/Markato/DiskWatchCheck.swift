#if DEBUG
import AppKit

@MainActor enum DiskWatchCheck {
    static func run(_ document:MarkdownDocument) async throws {
        DispatchQueue.main.asyncAfter(deadline:.now()+20){fatalError("Disk check timed out")}
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:directory)}
        let file=directory.appendingPathComponent("notes.md")
        let editor=document.windowControllers.first as! EditorWindowController
        func wait(_ label:String,_ ready:()->Bool) async throws {
            for _ in 0..<120 {
                if ready() {NSLog("PASS %@",label);return}
                try await Task.sleep(nanoseconds:50_000_000)
            }
            fatalError("Timed out: \(label), warning=\(String(describing:document.warning)), edited=\(document.isDocumentEdited), text=\(document.source.string.prefix(50))")
        }
        try await document.save(to:file,ofType:"Markdown",for:.saveAsOperation)
        let long=(0..<180).map{"Paragraph \($0) with a little text.\n\n"}.joined()
        try Data(long.utf8).write(to:file,options:.atomic)
        try await wait("long document"){document.source.count==long.utf16.count}
        try await Task.sleep(nanoseconds:500_000_000)
        let anchor=(long as NSString).range(of:"Paragraph 90 ").location
        editor.source.debugAlignViewport(at:anchor,viewportY:100)
        let before=editor.source.debugRenderedViewportY(for:anchor)!
        let prefix="A new paragraph.\n\n"
        try Data((prefix+long).utf8).write(to:file,options:.atomic)
        try await wait("prepend"){document.source.count==(prefix+long).utf16.count}
        try await Task.sleep(nanoseconds:300_000_000)
        let after=editor.source.debugRenderedViewportY(for:anchor+prefix.utf16.count)!
        precondition(abs(after-before)<3,"Anchor moved from \(before) to \(after)")
        try Data("Hello 😀 world".utf8).write(to:file,options:.atomic)
        try await wait("atomic reload"){document.source.string=="Hello 😀 world"}
        editor.source.textView.setSelectedRange(NSRange(location:9,length:5))
        try Data("New Hello 😃 world".utf8).write(to:file)
        try await wait("in-place reload"){document.source.string=="New Hello 😃 world"}
        precondition(editor.source.textView.selectedRange()==NSRange(location:13,length:5))
        precondition(!document.isDocumentEdited)
        let window=editor.window!
        let cleanTitle=window.title
        editor.source.textView.insertText("My",replacementRange:NSRange(location:0,length:3))
        try await wait("native typing"){document.isDocumentEdited && window.isDocumentEdited}
        precondition(window.title==cleanTitle+" — Edited")
        try Data("Other".utf8).write(to:file,options:.atomic)
        try await wait("conflict"){document.warning == .changed}
        precondition(document.source.string=="My Hello 😃 world")
        let toolbar=editor.window!.toolbar!
        let button=toolbar.items.last!.view as! NSButton
        precondition(button.title.hasPrefix("Changed on disk"))
        editor.showDiskWarning(button)
        editor.showDiskWarning(button)
        precondition(toolbar.items.last?.view === button)
        var prompted=false
        document.testSaveResponse={prompted=true;return .alertFirstButtonReturn}
        document.save(nil)
        try await wait("normal Save detects conflict"){prompted}
        precondition(window.attachedSheet==nil && window.title==cleanTitle+" — Edited")
        let preserved=try Data(contentsOf:file)
        precondition(preserved==Data("Other".utf8))
        try Data(document.source.string.utf8).write(to:file,options:.atomic)
        try await wait("matching versions"){document.warning==nil && !document.isDocumentEdited}
        precondition(window.title==cleanTitle && !window.isDocumentEdited)

        try Data([0xff,0xff,0xff]).write(to:file)
        try await wait("invalid encoding"){document.warning == .unreadable}
        precondition(document.source.string=="My Hello 😃 world")
        try FileManager.default.removeItem(at:file)
        try await wait("deletion"){document.warning == .missing}
        for n in 1...8 {try Data("rapid \(n)".utf8).write(to:file,options:.atomic)}
        try await wait("recreation"){document.source.string=="rapid 8" && document.warning==nil}
        let bytes=Data([0xfe,0xff])+"Test\r\n".data(using:.utf16BigEndian)!
        try bytes.write(to:file,options:.atomic)
        try await wait("UTF-16"){document.source.string=="Test\r\n"}
        let encoded=try document.data(ofType:"Markdown")
        precondition(encoded==bytes && document.newline=="\r\n")
        document.replace(NSRange(location:0,length:4),with:"Saved")
        try await Task.sleep(nanoseconds:100_000_000)
        try await document.save(to:file,ofType:"Markdown",for:.saveOperation)
        let revision=document.revision
        try await Task.sleep(nanoseconds:400_000_000)
        precondition(document.revision==revision && document.warning==nil && !document.isDocumentEdited)
        precondition(window.title==cleanTitle && !window.isDocumentEdited)
        let copy=directory.appendingPathComponent("copy.md")
        try await document.save(to:copy,ofType:"Markdown",for:.saveAsOperation)
        try Data("ignored".utf8).write(to:file)
        try Data("new path".utf8).write(to:copy)
        try await wait("Save As"){document.source.string=="new path"}
        document.replace(NSRange(location:0,length:3),with:"my")
        try Data("external".utf8).write(to:copy,options:.atomic)
        try await wait("reload available"){document.warning == .changed}
        let stale=document.revision
        document.replace(NSRange(location:0,length:2),with:"local")
        document.reloadFromDisk(discardRevision:stale)
        precondition(document.source.string=="local path")
        document.reloadFromDisk(discardRevision:document.revision)
        try await wait("confirmed reload"){document.source.string=="external" && !document.isDocumentEdited}
        precondition(document.warning==nil && window.title=="copy.md")
        editor.source.textView.insertText("!",replacementRange:NSRange(location:8,length:0))
        try await wait("edited after reload"){window.title=="copy.md — Edited"}
        document.testSaveResponse={fatalError("Spurious external change after reload")}
        document.save(nil)
        try await wait("normal Save after reload"){
            precondition(window.attachedSheet==nil,"Unexpected AppKit warning after reload")
            return !document.isDocumentEdited && window.title=="copy.md"
        }
        let reSaved=try Data(contentsOf:copy)
        precondition(reSaved==Data("external!".utf8))
        document.replace(NSRange(location:0,length:9),with:"mine")
        try Data("theirs".utf8).write(to:copy,options:.atomic)
        var prompts=0
        document.testSaveResponse={
            prompts+=1
            if prompts==1 {try! Data("changed again".utf8).write(to:copy,options:.atomic)}
            return .alertThirdButtonReturn
        }
        try await document.save(to:copy,ofType:"Markdown",for:.saveOperation)
        let saved=try Data(contentsOf:copy)
        precondition(prompts==2 && saved==Data("mine".utf8))
        try await wait("explicit overwrite"){document.warning==nil && !document.isDocumentEdited}
        try Data("after save".utf8).write(to:copy)
        try await wait("watch after save"){document.source.string=="after save"}
        try await Task.detached {
            var error:NSError?
            NSFileCoordinator().coordinate(writingItemAt:copy,options:.forDeleting,error:&error) { url in
                try! FileManager.default.removeItem(at:url)
            }
            if let error {throw error}
        }.value
        try await wait("coordinated deletion"){document.warning == .missing}
        precondition(document.source.string=="after save")
        try await Task.sleep(nanoseconds:600_000_000)
        precondition(document.fileURL==copy && document.warning == .missing)
        print("Disk watch checks passed")
    }
}
#endif
