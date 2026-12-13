import Foundation
import MarkdownCore
import Testing

@Test func classifyPreviewLinksBeforeOpening() {
    let source=URL(fileURLWithPath:"/tmp/Docs/README.md")
    func link(_ value:String)->DocumentLink {DocumentLink(value,document:source)}
    #expect(link("#privacy-notice") == .anchor("privacy-notice"))
    #expect(link("README.md#%C3%BCber") == .anchor("über"))
    #expect(link("LEGAL.md#privacy-notice") == .file(URL(fileURLWithPath:"/tmp/Docs/LEGAL.md"),"privacy-notice"))
    #expect(link("../Guide Book.md") == .file(URL(fileURLWithPath:"/tmp/Guide Book.md"),nil))
    #expect(link("/tmp/file.md") == .file(URL(fileURLWithPath:"/tmp/file.md"),nil))
    #expect(link("file:///tmp/file.md#here") == .file(URL(fileURLWithPath:"/tmp/file.md"),"here"))
    for value in ["https://example.com/doc#here","http://example.org","mailto:user@example.org"] {
        #expect(link(value) == .external(URL(string:value)!))
    }
    for value in ["javascript:alert(1)","data:text/html,test","file://remote/tmp/file.md","custom:foo",""] {
        #expect(link(value) == .unsupported)
    }
    #expect(DocumentLink("#here",document:nil) == .anchor("here"))
    #expect(DocumentLink("relative.md",document:nil) == .unsupported)
}

@Test func anchorIndexTracksDuplicateHeadingsAndHTMLThroughSplices() {
    let doc=PreparedDocument()
    doc.adopt([
        .init(id:"a",kind:"ATXHeading1",from:0,to:10,headingTitle:"Über: Us!"),
        .init(id:"b",kind:"Paragraph",from:11,to:50,html:"<a name='Go'></a><div id=Here>Hi</div>"),
        .init(id:"c",kind:"ATXHeading2",from:51,to:61,headingTitle:"Über: Us!")
    ],revision:1,length:62)
    #expect(doc.anchor("über-us")?.offset==0)
    #expect(doc.anchor("über-us-1")?.offset==51)
    #expect(doc.anchor("Go")?.offset==11)
    #expect(doc.anchor("Here")?.offset==11)
    doc.apply(.init(prefix:1,suffix:1,shift:5,blocks:[
        .init(id:"d",kind:"Paragraph",from:11,to:55,html:"<span data-id='Here' id='New'></span>")
    ]),revision:2,length:67)
    #expect(doc.anchor("Go")==nil)
    #expect(doc.anchor("Here")==nil)
    #expect(doc.anchor("New")?.offset==11)
    #expect(doc.anchor("über-us-1")?.offset==56)
    doc.apply(.init(prefix:0,suffix:2,shift:-10,blocks:[]),revision:3,length:57)
    #expect(doc.anchor("über-us")?.offset==46)
    #expect(doc.anchor("über-us-1")==nil)
    #expect(doc.anchor("New")?.offset==1)
}
