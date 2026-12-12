import Foundation
import Security

// Assistant du trousseau de Hey Zo. Ne JAMAIS le modifier sans raison : le trousseau mémorise l'empreinte exacte
// de ce binaire (liste de partition). Tant qu'il ne change pas, « Toujours autoriser » tient pour toujours,
// même quand l'app est recompilée. Usage : heyzo-keys read|save|delete <compte> (save lit la valeur sur l'entrée).
let service = "com.enzo.heyzo"
let arguments = CommandLine.arguments
guard arguments.count == 3 else { exit(2) }
let account = arguments[2]
let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]

func openAccess() -> SecAccess? {
    var access: SecAccess?
    guard SecAccessCreate("Hey Zo" as CFString, nil, &access) == errSecSuccess, let access else { return nil }
    if let list = SecAccessCopyMatchingACLList(access, kSecACLAuthorizationDecrypt) as? [SecACL] {
        for acl in list { SecACLSetContents(acl, nil, "Hey Zo" as CFString, SecKeychainPromptSelector()) }
    }
    return access
}

switch arguments[1] {
case "read":
    var query = base
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: AnyObject?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    guard status == errSecSuccess, let data = result as? Data else { exit(status == errSecItemNotFound ? 1 : 3) }
    FileHandle.standardOutput.write(data)
case "save":
    let data = FileHandle.standardInput.readDataToEndOfFile()
    SecItemDelete(base as CFDictionary)
    var attributes = base
    attributes[kSecValueData as String] = data
    if let access = openAccess() { attributes[kSecAttrAccess as String] = access }
    exit(SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess ? 0 : 3)
case "delete":
    SecItemDelete(base as CFDictionary)
default:
    exit(2)
}
