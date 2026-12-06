// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "OfficeResume",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "office-resume", targets: ["OfficeResume"])],
    targets: [
        .executableTarget(name: "OfficeResume", resources: [
            .copy("Resources/outlook.js"), .copy("Resources/editor.applescript"), .copy("Resources/EditorSeeds"),
            .copy("Resources/word_body.py"), .copy("Resources/word_resume.applescript")
        ]),
        .testTarget(name: "OfficeResumeTests", dependencies: ["OfficeResume"], path: "Tests/OfficeResumeTests")
    ]
)
