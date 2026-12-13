import Foundation
import HTMLPreview
import Testing

@Test func completeHTMLContainsOrderedBlocksStylesAndSafetyPolicy() {
    let html=HTMLDocument.render(title:"A < B & \"C\"",fragments:["<h1>First</h1>","<p>Second</p>"])
    #expect(html.contains("<title>A &lt; B &amp; &quot;C&quot;</title>"))
    #expect(html.contains("Content-Security-Policy"))
    #expect(html.contains("default-src 'none'"))
    #expect(html.contains("@media print"))
    #expect(html.contains("@page { size: A4 portrait; margin: 15mm; }"))
    #expect(html.contains("font-size: 11pt"))
    #expect(html.contains("table, tr, img"))
    #expect(html.contains("max-height: 267mm"))
    #expect(html.contains(".katex"))
    #expect(html.range(of:"<h1>First</h1>")!.lowerBound < html.range(of:"<p>Second</p>")!.lowerBound)
    #expect(html.contains("<section class=\"astra-preview-block document-first\"><h1>First</h1></section>"))
    #expect(html.contains("<section class=\"astra-preview-block\"><p>Second</p></section>"))
    #expect(!html.contains("last-block"))
}

@Test func commentBubbleStatesUseTheirBorderAndFillWithoutAnExternalRing() {
    let stylesheet=HTMLPreviewResources.stylesheet as NSString
    for (state,selector) in [
        ("is-selected",".markato-comment-bubble.is-selected {"),
        ("is-comment-hovered",".markato-comment-bubble.is-comment-hovered:not(.is-selected) {")
    ] {
        let start=stylesheet.range(of:selector)
        guard start.location != NSNotFound else {
            Issue.record("Missing \(state) comment-bubble rule");continue
        }
        let tail=NSRange(location:start.location,length:stylesheet.length-start.location)
        let close=stylesheet.range(of:"}",options:[],range:tail)
        guard close.location != NSNotFound else {
            Issue.record("Unterminated \(state) comment-bubble rule");continue
        }
        let rule=stylesheet.substring(with:NSRange(location:start.location,
            length:NSMaxRange(close)-start.location))
        #expect(rule.contains("border-color:"))
        #expect(rule.contains("background:"))
        #expect(!rule.contains("outline:"))
        #expect(!rule.contains("outline-offset:"))
    }
    #expect(stylesheet.contains(".markato-comment-highlight.is-comment-hovered:not(.is-selected) {\n  background: rgba(255, 213, 79, .42);\n  box-shadow: inset 0 0 0 1px rgba(31, 35, 40, .88);"))
}

@Test func localImagesUseTheirAbsoluteFileURL() throws {
    let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer {try? FileManager.default.removeItem(at:directory)}
    try Data([0x89,0x50,0x4e,0x47]).write(to:directory.appendingPathComponent("image.png"))
    let fragment="<img src=\"astra-asset://image/?source=image.png\">"
    let html=HTMLDocument.render(title:"Image",fragments:[fragment],baseURL:directory)
    #expect(html.contains("src=\"\(directory.appendingPathComponent("image.png").absoluteString)\""))
    #expect(!html.contains("src=\"data:"))
    #expect(!html.contains("astra-asset:"))
}

@Test func remoteImagesRemainRemote() {
    let fragment="<img src=\"astra-asset://image/?source=https%3A%2F%2Fexample.com%2Fimage.png\">"
    let html=HTMLDocument.render(title:"Remote",fragments:[fragment])
    #expect(html.contains("src=\"https://example.com/image.png\""))
}

@Test func imageLoadingCanBeDeferredWithoutLosingItsResolvedSource() {
    let prepared=HTMLAssetPreparer(delayImages:true).prepare(
        "<img src=\"astra-asset://image/?source=image.png\" alt=\"image\">",
        baseURL:URL(fileURLWithPath:"/tmp/document",isDirectory:true))
    #expect(prepared.contains("src=\"\""))
    #expect(prepared.contains("data-astra-delayed-src=\"file:///tmp/document/image.png\""))

    let direct=HTMLAssetPreparer(delayImages:true).prepare(
        "<img src=\"https://example.com/slow.png\">",baseURL:nil)
    #expect(direct.contains("src=\"\""))
    #expect(direct.contains("data-astra-delayed-src=\"https://example.com/slow.png\""))
}

@Test func localImageMetadataReservesIntrinsicGeometry() throws {
    let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer {try? FileManager.default.removeItem(at:directory)}
    let svg=directory.appendingPathComponent("diagram.svg")
    try "<svg viewBox=\"0 0 640 360\"></svg>".write(to:svg,atomically:true,encoding:.utf8)
    let prepared=HTMLAssetPreparer().prepare(
        "<img src=\"astra-asset://image/?source=diagram.svg\">",baseURL:directory)
    #expect(prepared.contains("src=\"\(svg.absoluteString)\""))
    #expect(prepared.contains("width=\"640\""))
    #expect(prepared.contains("height=\"360\""))

    let fixedWidth=HTMLAssetPreparer().prepare(
        "<img width=\"320\" src=\"diagram.svg\">",baseURL:directory)
    #expect(fixedWidth.contains("width=\"320\""))
    #expect(fixedWidth.contains("height=\"180\""))

    let fixedHeight=HTMLAssetPreparer().prepare(
        "<img src=\"diagram.svg\" height='90'>",baseURL:directory)
    #expect(fixedHeight.contains("width=\"160\""))
    #expect(fixedHeight.contains("height='90'"))
}

@Test func rawImageSourcesResolveAgainstDocumentDirectory() {
    let base=URL(fileURLWithPath:"/tmp/My Project",isDirectory:true)
    let html="""
    <p align="center">
      <img src=".github/readme/recipe.png" width="250" alt="Recipe">
      &nbsp;
      <img data-src="keep" alt="A > B" SRC='.github/readme/library.png' width="250">
      &nbsp;
      <img src=.github/readme/plan.png width="250">
      <img src="../a b.png?x=1&amp;y=2">
    </p>
    """
    let result=HTMLAssetPreparer().prepare(html,baseURL:base)
    for name in ["recipe","library","plan"] {
        #expect(result.contains("src=\"file:///tmp/My%20Project/.github/readme/\(name).png\""))
    }
    #expect(result.contains("data-src=\"keep\" alt=\"A > B\""))
    #expect(result.contains("src=\"file:///tmp/a%20b.png?x=1&amp;y=2\""))
    #expect(result.components(separatedBy:"width=\"250\"").count==4)
    let missing=HTMLAssetPreparer(placeholders:true).prepare("<img src='no.png' alt='Missing'>",baseURL:base)
    #expect(missing.contains("data-missing-image=\"file:///tmp/My%20Project/no.png\""))
    #expect(missing.contains("⚠ Missing"))
}
