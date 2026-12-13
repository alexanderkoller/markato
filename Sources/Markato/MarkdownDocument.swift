import AppKit
import MarkdownCore

final class MarkdownDocument: NSDocument {
    private let sourceLock = NSLock()
    private var storedSource = TextRope()
    private var initialDecodedText: (revision:Int,text:String)?
    var source: TextRope { sourceLock.lock(); defer { sourceLock.unlock() }; return storedSource }
    private(set) var revision = 0
    private var encoding: String.Encoding = .utf8
    private var bom:[UInt8] = []
    private(set) var newline = "\n"
    let parser = ComrakWorker()
    private lazy var outputCoordinator=DocumentOutputCoordinator(document:self)
    var isProducingOutput:Bool {outputCoordinator.isBusy}
    var edited: ((NSRange, String, SourceEdit) -> Void)?
    override init() { super.init(); hasUndoManager = true; fileType = "Markdown" }
    override func makeWindowControllers() {
        // Parse on the worker while AppKit and Ultralight create the window. Comrak
        // prepares one AST; the first viewport receives only its records while
        // the complete manifest seeds the retained document trees.
        parser.request(rope:source,revision:revision,visible:NSRange(location:0,length:0),renderHTML:false) {result in
            if case .failure(let error)=result {NSLog("Initial syntax preparation failed: %@",error.localizedDescription)}
        }
        let controller = EditorWindowController(document: self)
        addWindowController(controller)
        startWatching()
    }
    func replace(_ range: NSRange, with text: String, selection: NSRange? = nil,
                 undoSelection:NSRange? = nil,name: String = "Typing") {
        let previous = source.string(in: range)
        let inverse = NSRange(location:range.location,length:text.utf16.count)
        undoManager?.registerUndo(withTarget:self) { doc in
            doc.replace(inverse,with:previous,selection:undoSelection ?? range,
                undoSelection:selection,name:name)
        }
        undoManager?.setActionName(name)
        sourceLock.lock(); storedSource = storedSource.replacing(range, with:text);initialDecodedText=nil;sourceLock.unlock()
        revision += 1
        let change:NSDocument.ChangeType=undoManager?.isUndoing == true ? .changeUndone : undoManager?.isRedoing == true ? .changeRedone : .changeDone
        // Native text callbacks arrive while NSTextStorage is inside its edit
        // transaction. Updating the title can synchronously draw the window;
        // defer that notification so TextKit never lays out an open edit.
        pendingChanges+=1
        DispatchQueue.main.async { [weak self] in
            guard let self else{return}
            self.pendingChanges-=1
            self.updateChangeCount(change)
            if self.warning == .changed,
               self.source.count==self.conflictLength || !self.isDocumentEdited {self.checkDisk()}
        }
        let edit = SourceEdit(range:range, insertedLength:text.utf16.count)
        parser.record(edit,revision:revision)
        edited?(selection ?? NSRange(location:range.location+text.utf16.count,length:0),text,edit)
    }
    /// Rewrites derived, in-file metadata without creating a second undo item
    /// or changing the document's dirty state. The user edit that caused this
    /// rewrite already owns both of those responsibilities.
    func replaceMetadata(_ range:NSRange,with text:String,selection:NSRange) {
        sourceLock.lock();storedSource=storedSource.replacing(range,with:text);initialDecodedText=nil;sourceLock.unlock()
        revision += 1
        let edit=SourceEdit(range:range,insertedLength:text.utf16.count)
        parser.record(edit,revision:revision)
        edited?(selection,text,edit)
    }
    func setInitialText(_ text: String) {
        let oldCount = source.count
        let nextRevision=revision+1
        let units=Array(text.utf16)
        // Comrak consumes the decoded immutable string while the edit-ready
        // rope is built on this thread. The first viewport request is queued
        // behind this parse and reuses the copied Swift records.
        parser.prepareInitial(units,revision:nextRevision)
        #if DEBUG
        let ropeWork=TimingDiagnostics.shared.begin("document.rope")
        #endif
        let replacement=TextRope(units:units)
        #if DEBUG
        TimingDiagnostics.shared.end(ropeWork,values:["characters":Double(text.utf16.count)])
        #endif
        sourceLock.lock(); storedSource = replacement; sourceLock.unlock(); revision=nextRevision
        sourceLock.lock();initialDecodedText=(revision,text);sourceLock.unlock()
        edited?(NSRange(location:0,length:0),text,SourceEdit(range:NSRange(location:0,length:oldCount),insertedLength:text.utf16.count))
    }
    override func read(from data: Data, ofType typeName: String) throws {
        #if DEBUG
        let readWork=TimingDiagnostics.shared.begin("document.read")
        defer {TimingDiagnostics.shared.end(readWork,values:["bytes":Double(data.count)])}
        let decodeWork=TimingDiagnostics.shared.begin("document.decode")
        #endif
        let file=try MarkdownFile(data)
        #if DEBUG
        TimingDiagnostics.shared.end(decodeWork)
        #endif
        encoding=file.encoding; bom=file.bom
        base = .bytes(data)
        setInitialText(file.text)
        newline = source.containsCRLF ? "\r\n" : "\n"
    }
    /// Reuses NSDocument's decoded String for the first TextKit population.
    /// The rope remains the authoritative editable representation after that.
    func takeInitialText(for revision:Int)->String? {
        sourceLock.lock();defer{sourceLock.unlock()}
        guard initialDecodedText?.revision==revision else{return nil}
        let text=initialDecodedText?.text;initialDecodedText=nil;return text
    }
    override func data(ofType typeName: String) throws -> Data {
        guard var data = source.string.data(using:encoding) else { throw NSError(domain:NSCocoaErrorDomain,code:NSFileWriteInapplicableStringEncodingError) }
        if !bom.isEmpty {data.insert(contentsOf:bom,at:0)}
        if saving {written=data}
        return data
    }
    enum DiskWarning:String {
        case changed="Changed on disk", missing="Deleted on disk", unreadable="Can’t read file"
    }
    private let watch=DiskWatch()
    private var base:DiskVersion?
    private var conflictLength:Int?
    private var pendingChanges=0
    private var saving=false
    private(set) var applyingDiskEdit=false
    private(set) var warning:DiskWarning? {
        didSet {if warning != oldValue {editor?.displayDiskWarning(warning)}}
    }
    private var editor:EditorWindowController? {windowControllers.first as? EditorWindowController}

    override var fileURL:URL? {
        didSet {
            DispatchQueue.main.async { [weak self] in self?.startWatching() }
        }
    }

    private func startWatching() {
        guard editor != nil,!saving,watch.url != fileURL else{return}
        watch.changed={ [weak self] in self?.checkDisk() }
        watch.observe(fileURL)
        checkDisk()
    }

    override func close() {
        watch.observe(nil)
        super.close()
    }

    override func presentedItemDidChange() {
        DispatchQueue.main.async { [weak self] in self?.checkDisk() }
    }

    private func finishTypingGroup() {
        // AppKit counts the event group when it closes. Finish it before
        // marking identical content clean. NSDocument handles saves itself.
        if let undo=undoManager,undo.groupsByEvent,undo.groupingLevel==1,
           !undo.isUndoing,!undo.isRedoing {undo.endUndoGrouping()}
    }

    private func checkDisk(discardRevision:Int?=nil) {
        guard !saving,watch.url==fileURL else{return}
        let snapshot=revision
        watch.check(presenter:self,base:base,source:source,force:discardRevision != nil) { [weak self] update in
            guard let self,!self.saving,self.watch.url==self.fileURL else{return}
            guard let update else {self.warning = .unreadable;return}
            if update.version == .missing {self.warning = .missing;return}
            self.fileModificationDate=update.date
            if update.unchanged {
                self.warning=nil
                return
            }
            guard let file=update.file else {self.warning = .unreadable;return}
            self.conflictLength=update.length
            guard snapshot==self.revision else {
                self.warning = .changed
                self.checkDisk()
                return
            }
            if update.difference != nil,discardRevision != snapshot,
               self.isDocumentEdited || self.pendingChanges>0 {
                self.warning = .changed
                return
            }
            self.base=update.version
            self.encoding=file.encoding;self.bom=file.bom
            self.warning=nil
            if let (edit,inserted)=update.difference {
                self.applyDiskEdit(edit,inserted)
            }
            self.finishTypingGroup()
            self.updateChangeCount(.changeCleared)
        }
    }

    private func applyDiskEdit(_ edit:SourceEdit,_ inserted:String) {
        let selection=editor?.source.textView.selectedRange() ?? NSRange(location:0,length:0)
        func shift(_ offset:Int)->Int {
            if offset<edit.range.location {return offset}
            if offset>=NSMaxRange(edit.range) {return offset+edit.insertedLength-edit.range.length}
            return edit.range.location+min(offset-edit.range.location,edit.insertedLength)
        }
        let start=shift(selection.location)
        let selected=NSRange(location:start,length:shift(NSMaxRange(selection))-start)
        undoManager?.removeAllActions()
        applyingDiskEdit=true
        defer {applyingDiskEdit=false}
        replaceMetadata(edit.range,with:inserted,selection:selected)
        newline=source.containsCRLF ? "\r\n":"\n"
    }

    func reloadFromDisk(discardRevision:Int) {
        guard revision==discardRevision,warning == .changed else{return}
        checkDisk(discardRevision:discardRevision)
    }

    func confirmReload() {
        guard let window=editor?.window,warning == .changed else{return}
        let snapshot=revision
        let alert=NSAlert()
        alert.messageText="Discard your edits and reload from disk?"
        alert.informativeText="Your unsaved edits will be lost."
        alert.addButton(withTitle:"Cancel")
        alert.addButton(withTitle:"Reload").hasDestructiveAction=true
        alert.beginSheetModal(for:window) { [weak self] response in
            if response == .alertSecondButtonReturn {self?.reloadFromDisk(discardRevision:snapshot)}
        }
    }

    // NSDocument calls writeSafely inside its coordinated write, potentially
    // on a worker thread. Only approve the exact version the user accepted.
    private struct DiskChanged:Error {let version:DiskVersion}
    private var expected:DiskVersion?
    private var written:Data?

    #if DEBUG
    var testSaveResponse:(()->NSApplication.ModalResponse)?
    #endif

    override func writeSafely(to url:URL,ofType typeName:String,for operation:NSDocument.SaveOperationType) throws {
        if let expected {
            let current=try DiskVersion.read(url)
            if current != expected {throw DiskChanged(version:current)}
        }
        try super.writeSafely(to:url,ofType:typeName,for:operation)
    }

    override func save(withDelegate delegate:Any?,didSave didSaveSelector:Selector?,
                       contextInfo:UnsafeMutableRawPointer?) {
        // AppKit's preliminary check compares against the last open/save,
        // which predates regional reloads. For watched files use the exact
        // bytes accepted at reload inside the coordinated write instead.
        guard let url=fileURL,url==watch.url,let type=fileType,base != nil,!isDraft else {
            super.save(withDelegate:delegate,didSave:didSaveSelector,contextInfo:contextInfo)
            return
        }
        save(to:url,ofType:type,for:.saveOperation,delegate:delegate,
             didSave:didSaveSelector,contextInfo:contextInfo)
    }

    override func save(to url:URL,ofType typeName:String,for operation:NSDocument.SaveOperationType,
                       completionHandler:@escaping (Error?)->Void) {
        // Let the deferred TextKit change count run before AppKit takes
        // its save token, including when a command edits and saves at once.
        if pendingChanges>0 {
            DispatchQueue.main.async {
                self.save(to:url,ofType:typeName,for:operation,completionHandler:completionHandler)
            }
            return
        }
        saveChecked(to:url,type:typeName,operation:operation,approved:nil,completion:completionHandler)
    }

    private func saveChecked(to url:URL,type:String,operation:NSDocument.SaveOperationType,
                             approved:DiskVersion?,completion:@escaping (Error?)->Void) {
        guard !saving else {completion(CocoaError(.userCancelled));return}
        saving=true
        watch.invalidate()
        expected=approved ?? (url.standardizedFileURL==fileURL?.standardizedFileURL ? base:nil)
        written=nil
        super.save(to:url,ofType:type,for:operation) { error in
            self.saving=false
            self.expected=nil
            if error==nil,operation == .saveOperation || operation == .saveAsOperation {
                self.base=self.written.map(DiskVersion.bytes)
                self.warning=nil
            }
            self.written=nil
            self.startWatching()
            self.checkDisk()
            let underlying=(error as NSError?)?.userInfo[NSUnderlyingErrorKey]
            guard let conflict=(error as? DiskChanged) ?? (underlying as? DiskChanged),let window=self.editor?.window else {
                completion(error);return
            }
            let alert=NSAlert()
            alert.messageText=conflict.version == .missing ? "Recreate the deleted file?" : "Overwrite the file on disk?"
            alert.informativeText="Save As keeps your edits in a separate file."
            alert.addButton(withTitle:"Cancel")
            alert.addButton(withTitle:"Save As…")
            alert.addButton(withTitle:conflict.version == .missing ? "Recreate":"Overwrite").hasDestructiveAction=true
            let respond:(NSApplication.ModalResponse)->Void = { response in
                if response == .alertThirdButtonReturn {
                    self.saveChecked(to:url,type:type,operation:operation,approved:conflict.version,completion:completion)
                } else {
                    completion(CocoaError(.userCancelled))
                    if response == .alertSecondButtonReturn {self.saveAs(nil)}
                }
            }
            #if DEBUG
            if let response=self.testSaveResponse {respond(response());return}
            #endif
            alert.beginSheetModal(for:window,completionHandler:respond)
        }
    }
    @objc func exportHTML(_ sender:Any?) {outputCoordinator.exportHTML(sender)}
    override func printDocument(_ sender:Any?) {outputCoordinator.printDocument(sender)}
    override func saveToPDF(_ sender:Any?) {outputCoordinator.exportPDF(sender)}
    override func canAsynchronouslyWrite(to url: URL, ofType typeName: String, for saveOperation: NSDocument.SaveOperationType) -> Bool { true }
    #if DEBUG
    func debugExportPDF(to url:URL) {outputCoordinator.debugExportPDF(to:url)}
    #endif
}
