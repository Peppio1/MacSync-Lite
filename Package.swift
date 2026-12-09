// swift-tools-version: 5.9
import PackageDescription
let package = Package(name:"MacSyncLite", platforms:[.macOS(.v13)], products:[
    .library(name:"MacSyncLiteCore",targets:["MacSyncLiteCore"]),
    .executable(name:"MacSyncLite",targets:["MacSyncLite"])
], targets:[
    .binaryTarget(name:"Sparkle",url:"https://github.com/sparkle-project/Sparkle/releases/download/2.10.0/Sparkle-for-Swift-Package-Manager.zip",checksum:"17e28312b8e18ab7cdbbe09a6fb28cc55a5479ec6c371dbc07cdecd2a14fd959"),
    .target(name:"MacSyncLiteCore",linkerSettings:[.linkedLibrary("sqlite3")]),
    .executableTarget(name:"MacSyncLite",dependencies:["MacSyncLiteCore","Sparkle"],linkerSettings:[.linkedFramework("NetFS"),.unsafeFlags(["-Xlinker","-rpath","-Xlinker","@executable_path/../Frameworks"])]),
    .testTarget(name:"MacSyncLiteCoreTests",dependencies:["MacSyncLiteCore"])
])
