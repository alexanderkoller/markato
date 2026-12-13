import Foundation

/// Keep fragment-only references distinct from paths until the document is known.
public enum DocumentLink:Equatable,Sendable {
    case anchor(String)
    case file(URL,String?)
    case external(URL)
    case unsupported

    public init(_ href:String,document:URL?) {
        let value=href.trimmingCharacters(in:.whitespacesAndNewlines)
        if value.hasPrefix("#") {
            let fragment=String(value.dropFirst())
            self = .anchor(fragment.removingPercentEncoding ?? fragment)
            return
        }
        let base=document ?? (value.hasPrefix("/") ? URL(fileURLWithPath:"/"):nil)
        guard !value.isEmpty,!value.hasPrefix("//"),
              let url=URL(string:value,relativeTo:base)?.absoluteURL else{self = .unsupported;return}
        switch url.scheme?.lowercased() {
        case "http","https":
            self=url.host?.isEmpty==false ? .external(url):.unsupported
        case "mailto": self = .external(url)
        case "file":
            guard ["","localhost"].contains(url.host?.lowercased() ?? ""),url.path.hasPrefix("/"),
                  !url.path.contains("\0") else{self = .unsupported;return}
            let file=URL(fileURLWithPath:url.path,isDirectory:false).standardizedFileURL
            let fragment=url.fragment(percentEncoded:false)
            if let fragment,file==document?.standardizedFileURL {self = .anchor(fragment)}
            else {self = .file(file,fragment)}
        default:self = .unsupported
        }
    }

    static func slug(_ title:String)->String {
        var result=""
        for scalar in title.lowercased().unicodeScalars {
            switch scalar.properties.generalCategory {
            case .lowercaseLetter,.uppercaseLetter,.titlecaseLetter,.modifierLetter,.otherLetter,
                 .nonspacingMark,.spacingMark,.enclosingMark,.decimalNumber,.letterNumber,.otherNumber,
                 .connectorPunctuation:
                result.unicodeScalars.append(scalar)
            default:
                if scalar==" " || scalar=="-" {result.append("-")}
            }
        }
        return result
    }
}

/// Attribute ranges refer to the original fragment, so rewriting a URL preserves
/// surrounding markup, including quoted '>' characters and data-src attributes.
public struct HTMLTag {
    public struct Attribute {
        public let value:String
        public let range:Range<String.Index>
    }
    public let name:String
    public let range:Range<String.Index>
    public let attributes:[String:Attribute]
    private static let tags=try! NSRegularExpression(pattern:#"<!--[\s\S]*?-->|<([A-Za-z][\w:.-]*)(?:[^<>"']|"[^"]*"|'[^']*')*>"#)
    private static let fields=try! NSRegularExpression(pattern:#"\s+([^\s/=>]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#)
    public static func matches(in html:String)->[HTMLTag] {
        tags.matches(in:html,range:NSRange(html.startIndex...,in:html)).compactMap { match in
            guard let name=Range(match.range(at:1),in:html),let range=Range(match.range,in:html) else{return nil}
            var attributes=[String:Attribute]()
            for field in fields.matches(in:html,range:match.range) {
                guard let key=Range(field.range(at:1),in:html),let full=Range(field.range,in:html),
                      let capture=(2...4).compactMap({Range(field.range(at:$0),in:html)}).first else{continue}
                let value=String(html[capture]).replacingOccurrences(of:"&quot;",with:"\"")
                    .replacingOccurrences(of:"&#39;",with:"'").replacingOccurrences(of:"&amp;",with:"&")
                attributes[String(html[key]).lowercased()]=Attribute(value:value,range:key.lowerBound..<full.upperBound)
            }
            return HTMLTag(name:html[name].lowercased(),range:range,attributes:attributes)
        }
    }

    static func anchors(in html:String)->[String] {
        matches(in:html).flatMap { tag in
            [tag.attributes["id"]?.value,tag.name=="a" ? tag.attributes["name"]?.value:nil].compactMap{$0}
        }
    }
}
