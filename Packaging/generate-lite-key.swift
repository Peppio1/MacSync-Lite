import Foundation
import CryptoKit
import Darwin

// Run on a trusted Mac. Only the PUBLIC key is printed.
guard CommandLine.arguments.count<=2 else {exit(2)}
let directory=URL(fileURLWithPath:CommandLine.arguments.count==2 ? CommandLine.arguments[1] :
    NSHomeDirectory()+"/MacSync-Lite-Signing",isDirectory:true)
guard directory.path.withCString({mkdir($0,mode_t(0o700))})==0 else {
    FileHandle.standardError.write(Data("Cartella già esistente o non accessibile; nessuna chiave sovrascritta.\n".utf8));exit(1)
}
let key=Curve25519.Signing.PrivateKey()
let secret=directory.appendingPathComponent("private-key.txt")
let publicFile=directory.appendingPathComponent("public-key.txt")
let fd=secret.path.withCString{Darwin.open($0,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,mode_t(0o600))}
guard fd>=0 else{exit(1)}
let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
try handle.write(contentsOf:Data(key.rawRepresentation.base64EncodedString().utf8))
try handle.synchronize();try handle.close()
let publicKey=key.publicKey.rawRepresentation.base64EncodedString()
try Data((publicKey+"\n").utf8).write(to:publicFile,options:.withoutOverwriting)
print("Chiave PUBBLICA: "+publicKey)
print("Chiave privata salvata in: "+secret.path+" (non condividere)")
