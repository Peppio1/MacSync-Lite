// swift-tools-version: 5.9
import PackageDescription
let package = Package(name:"MacSyncLite", platforms:[.macOS(.v13)], products:[
    .library(name:"MacSyncLiteCore",targets:["MacSyncLiteCore"]),
    .executable(name:"MacSyncLite",targets:["MacSyncLite"])
], targets:[
    .target(name:"MacSyncLiteCore",linkerSettings:[.linkedLibrary("sqlite3")]),
    .executableTarget(name:"MacSyncLite",dependencies:["MacSyncLiteCore"]),
    .testTarget(name:"MacSyncLiteCoreTests",dependencies:["MacSyncLiteCore"])
])
