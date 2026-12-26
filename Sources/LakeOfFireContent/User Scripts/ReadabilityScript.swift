import Foundation
import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import SwiftUIWebView
import LakeOfFireCore
import LakeOfFireAdblock
import SwiftReadability

public struct Readability: Sendable {
    public static let shared = Readability()
    
    public let userScriptSource: String
    public let css: String
    public let scripts: String
    
    public init(meaningfulContentMinChars: Int = 1) {
        var readabilityJS: String
        var readabilityInitializationJS: String
        var domPurifyJS: String
        var readabilityOriginalJS: String
        var readabilityReaderModeJS: String
        
        var mozillaCSS: String
        var swiftReadabilityCSS: String
        
        do {
            mozillaCSS = try loadModuleFile(name: "Reader", type: "css", subdirectory: "CSS", in: Bundle.module)
            swiftReadabilityCSS = try loadModuleFile(name: "SwiftReadability", type: "css", subdirectory: "CSS", in: Bundle.module)
            
            readabilityJS = try SwiftReadability.ReadabilityJavaScriptResource.source()
            domPurifyJS = try loadModuleFile(name: "dompurify.min", type: "js", subdirectory: "User Scripts", in: Bundle.module)
            readabilityInitializationJS = try loadModuleFile(name: "readability_initialization.template", type: "js", subdirectory: "User Scripts", in: Bundle.module)
            readabilityOriginalJS = try loadModuleFile(name: "readability_view_original", type: "js", subdirectory: "User Scripts", in: Bundle.module)
            readabilityReaderModeJS = try loadModuleFile(name: "readability_reader_mode", type: "js", subdirectory: "User Scripts", in: Bundle.module)
        } catch {
            fatalError("Couldn't load Readability scripts. \(error)")
        }
        scripts = [
            readabilityOriginalJS,
            readabilityReaderModeJS,
        ].joined(separator: "\n;\n")
//        let regex = try! NSRegularExpression(pattern: "(\\|`|[$])", options: [])
//        let range = NSRange(location: 0, length: scripts.utf16.count)
//        let escapedScripts = regex.stringByReplacingMatches(in: scripts, options: [], range: range, withTemplate: "\\$1")

        css = mozillaCSS + swiftReadabilityCSS
        
        readabilityInitializationJS = readabilityInitializationJS
            .replacingOccurrences(of: "##CHAR_THRESHOLD##", with: String(meaningfulContentMinChars))
            .replacingOccurrences(of: "##CSS##", with: css)
//            .replacingOccurrences(of: "##SCRIPT##", with: escapedScripts)
            .replacingOccurrences(of: "##SCRIPT##", with: scripts)
        
        userScriptSource = """
        if (window.location.protocol !== 'ebook:') {
        \(domPurifyJS)
        \(readabilityJS)
        \(readabilityInitializationJS)
        }
        """
    }
    
    public var userScript: WebViewUserScript {
        WebViewUserScript(
            source: userScriptSource,
//            injectionTime: .atDocumentStart,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true,//false,
            in: .page,
            allowedDomains: Set(),
            excludedSchemes: ["ebook"]
        )
    }
}
