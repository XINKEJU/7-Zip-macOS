// Z7Keychain.m — 归档密码的钥匙串存取（说明见 Z7Keychain.h）

#import "Z7Keychain.h"
#import <Security/Security.h>

static NSString *const kZ7KeychainService = @"org.7-zip.macos";

NSString *Z7KeychainServiceName(void) { return kZ7KeychainService; }

static NSMutableDictionary *Z7KeychainQuery(NSString *archivePath)
{
    return [@{(id)kSecClass: (id)kSecClassGenericPassword,
              (id)kSecAttrService: kZ7KeychainService,
              (id)kSecAttrAccount: [archivePath stringByStandardizingPath]} mutableCopy];
}

NSString *Z7KeychainLoadPassword(NSString *archivePath)
{
    if (!archivePath.length) return nil;
    NSMutableDictionary *q = Z7KeychainQuery(archivePath);
    q[(id)kSecReturnData] = @YES;
    q[(id)kSecMatchLimit] = (id)kSecMatchLimitOne;
    CFTypeRef out = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &out) != errSecSuccess || !out) {
        return nil;
    }
    NSString *pw = [[NSString alloc] initWithData:(__bridge_transfer NSData *)out
                                         encoding:NSUTF8StringEncoding];
    return pw.length ? pw : nil;
}

BOOL Z7KeychainStorePassword(NSString *archivePath, NSString *password)
{
    if (!archivePath.length || !password.length) return NO;
    SecItemDelete((__bridge CFDictionaryRef)Z7KeychainQuery(archivePath));
    NSMutableDictionary *add = Z7KeychainQuery(archivePath);
    add[(id)kSecValueData] = [password dataUsingEncoding:NSUTF8StringEncoding];
    add[(id)kSecAttrLabel] = [NSString stringWithFormat:@"7-Zip 归档密码（%@）",
                              archivePath.lastPathComponent ?: archivePath];
    return SecItemAdd((__bridge CFDictionaryRef)add, NULL) == errSecSuccess;
}

void Z7KeychainForgetPassword(NSString *archivePath)
{
    if (!archivePath.length) return;
    SecItemDelete((__bridge CFDictionaryRef)Z7KeychainQuery(archivePath));
}

NSArray<NSString *> *Z7KeychainAllAccounts(void)
{
    NSMutableDictionary *q = [@{(id)kSecClass: (id)kSecClassGenericPassword,
                                (id)kSecAttrService: kZ7KeychainService,
                                (id)kSecMatchLimit: (id)kSecMatchLimitAll,
                                (id)kSecReturnAttributes: @YES} mutableCopy];
    CFTypeRef out = NULL;
    OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)q, &out);
    if (st != errSecSuccess || !out) return @[];
    NSArray *items = (__bridge_transfer NSArray *)out;
    NSMutableSet *acc = [NSMutableSet set];
    for (NSDictionary *d in items) {
        NSString *a = d[(id)kSecAttrAccount];
        if (a.length) [acc addObject:a];
    }
    return [acc.allObjects sortedArrayUsingSelector:@selector(compare:)];
}
