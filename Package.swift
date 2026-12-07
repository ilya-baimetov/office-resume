// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "OfficeResume",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "office-resume", targets: ["OfficeResume"])],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1")],
    targets: [
        .executableTarget(name: "OfficeResume", dependencies: [.product(name: "Sparkle", package: "Sparkle")], resources: [
            .copy("Resources/outlook.js"), .copy("Resources/editor.applescript"), .copy("Resources/EditorSeeds"),
            .copy("Resources/word_body.py"), .copy("Resources/word_resume.applescript")
        ], linkerSettings: [
            .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                          "-Xlinker", "-rpath", "-Xlinker", "@executable_path"])
        ]),
        .testTarget(name: "OfficeResumeTests", dependencies: ["OfficeResume"], path: "Tests/OfficeResumeTests")
    ]
)
