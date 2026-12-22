// Standard Steam IAuthenticationService QR & Password+Guard sign-in client.
// Uses a neutral, user-configurable device name (defaults to "MacBook" in Settings)
// and never stores or logs passwords.
#import "SteamAuth.h"
#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>
#import <Security/Security.h>

NSString *const AoeSteamRefreshTokenKey = @"refresh_token";
NSString *const AoeSteamAccountNameKey = @"account_name";
NSString *const AoeSteamID64Key = @"steam_id";

static void PutVarint(NSMutableData *out, uint64_t v) {
    do {
        uint8_t b = v & 0x7f;
        v >>= 7;
        if (v) b |= 0x80;
        [out appendBytes:&b length:1];
    } while (v);
}
static void PutInt(NSMutableData *out, int f, uint64_t v) { PutVarint(out, (uint64_t)f << 3); PutVarint(out, v); }
static void PutBytes(NSMutableData *out, int f, NSData *v) {
    PutVarint(out, ((uint64_t)f << 3) | 2);
    PutVarint(out, v.length);
    [out appendData:v];
}
static void PutStr(NSMutableData *out, int f, NSString *v) {
    PutBytes(out, f, [v dataUsingEncoding:NSUTF8StringEncoding]);
}

static BOOL GetVarint(const uint8_t *b, NSUInteger len, NSUInteger *at, uint64_t *val) {
    *val = 0;
    for (int sh = 0; *at < len && sh < 64; sh += 7) {
        uint8_t c = b[(*at)++];
        *val |= (uint64_t)(c & 0x7f) << sh;
        if (!(c & 0x80)) return YES;
    }
    return NO;
}

static NSDictionary *ParsePB(NSData *data) {
    NSMutableDictionary *fields = [NSMutableDictionary dictionary];
    const uint8_t *b = data.bytes;
    NSUInteger len = data.length, at = 0;
    while (at < len) {
        uint64_t key, val;
        if (!GetVarint(b, len, &at, &key)) break;
        int wt = key & 7;
        NSNumber *f = @(key >> 3);
        if (wt == 0) { if (!GetVarint(b, len, &at, &val)) break; fields[f] = @(val); }
        else if (wt == 2) {
            if (!GetVarint(b, len, &at, &val) || at + val > len) break;
            fields[f] = [data subdataWithRange:NSMakeRange(at, val)];
            at += val;
        } else if (wt == 5) {
            if (at + 4 > len) break;
            float fl; memcpy(&fl, b + at, 4); fields[f] = @(fl); at += 4;
        } else if (wt == 1) {
            if (at + 8 > len) break;
            uint64_t v64; memcpy(&v64, b + at, 8); fields[f] = @(v64); at += 8;
        } else break;
        NSString *allKey = [NSString stringWithFormat:@"*%@", f];
        if (!fields[allKey]) fields[allKey] = [NSMutableArray array];
        [fields[allKey] addObject:fields[f]];
    }
    return fields;
}

static NSString *PBStr(id v) {
    return [v isKindOfClass:NSData.class] ? [[NSString alloc] initWithData:v encoding:NSUTF8StringEncoding] : nil;
}

static NSDictionary *AuthCall(NSString *method, NSData *body, int *eresult, NSString **error) {
    NSString *enc = [[body base64EncodedStringWithOptions:0]
        stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.alphanumericCharacterSet];
    BOOL isGet = [method isEqualToString:@"GetPasswordRSAPublicKey"];
    NSString *url = [NSString stringWithFormat:@"https://api.steampowered.com/IAuthenticationService/%@/v1/", method];
    if (isGet) url = [url stringByAppendingFormat:@"?input_protobuf_encoded=%@", enc];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    req.timeoutInterval = 20;
    if (!isGet) {
        req.HTTPMethod = @"POST";
        [req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
        req.HTTPBody = [[@"input_protobuf_encoded=" stringByAppendingString:enc] dataUsingEncoding:NSUTF8StringEncoding];
    }
    __block NSData *reply = nil;
    __block NSHTTPURLResponse *resp = nil;
    __block NSError *fail = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        reply = d; resp = (NSHTTPURLResponse *)r; fail = e;
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    NSString *hdr = [resp valueForHTTPHeaderField:@"x-eresult"];
    *eresult = hdr ? hdr.intValue : (resp.statusCode == 200 ? 1 : 0);
    if (fail || resp.statusCode != 200) {
        if (error) *error = fail ? fail.localizedDescription
                                 : [NSString stringWithFormat:@"%@ HTTP %ld (eresult %d)", method, (long)resp.statusCode, *eresult];
        return nil;
    }
    return ParsePB(reply ?: [NSData data]);
}

static NSString *SteamIDFromJWT(NSString *jwt) {
    NSArray *parts = [jwt componentsSeparatedByString:@"."];
    if (parts.count < 2) return nil;
    NSString *p = [[parts[1] stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
                   stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    while (p.length % 4) p = [p stringByAppendingString:@"="];
    NSData *json = [[NSData alloc] initWithBase64EncodedString:p options:0];
    NSDictionary *claims = json ? [NSJSONSerialization JSONObjectWithData:json options:0 error:nil] : nil;
    id sub = [claims isKindOfClass:NSDictionary.class] ? claims[@"sub"] : nil;
    return [sub isKindOfClass:NSString.class] ? sub : nil;
}

static NSDictionary *PollToken(uint64_t clientID, NSData *reqID, double interval, NSTimeInterval timeout,
                               NSString *challenge, AoeSteamChallengeHandler onChallenge, NSString **error) {
    int eresult = 0;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (deadline.timeIntervalSinceNow > 0) {
        [NSThread sleepForTimeInterval:interval];
        NSMutableData *poll = [NSMutableData data];
        PutInt(poll, 1, clientID);
        PutBytes(poll, 2, reqID);
        NSString *err = nil;
        NSDictionary *st = AuthCall(@"PollAuthSessionStatus", poll, &eresult, &err);
        if (!st) { if (error) *error = err; return nil; }
        if (st[@1]) clientID = [st[@1] unsignedLongLongValue];
        NSString *next = PBStr(st[@2]);
        if (onChallenge && next.length && ![next isEqualToString:challenge]) {
            challenge = next;
            onChallenge(challenge);
        }
        NSString *token = PBStr(st[@3]);
        if (token.length) {
            NSString *account = PBStr(st[@6]) ?: @"";
            NSString *sid = SteamIDFromJWT(token);
            if (!sid) { if (error) *error = @"Steam token missing subject"; return nil; }
            return @{AoeSteamRefreshTokenKey: token, AoeSteamAccountNameKey: account, AoeSteamID64Key: sid};
        }
    }
    if (error) *error = @"Sign-in timed out";
    return nil;
}

static NSData *BuildDeviceDetails(NSString *name) {
    NSMutableData *d = [NSMutableData data];
    PutStr(d, 1, name);
    PutInt(d, 2, 1); // k_EAuthTokenPlatformType_SteamClient
    return d;
}

NSDictionary *AoeSteamQRSignIn(NSString *deviceName, NSTimeInterval timeout,
                               AoeSteamChallengeHandler onChallenge, NSString **error) {
    NSMutableData *begin = [NSMutableData data];
    PutStr(begin, 1, deviceName);
    PutInt(begin, 2, 1);
    PutBytes(begin, 3, BuildDeviceDetails(deviceName));
    PutStr(begin, 4, @"Client");
    int eresult = 0;
    NSDictionary *s = AuthCall(@"BeginAuthSessionViaQR", begin, &eresult, error);
    if (!s || eresult != 1) {
        if (error && !*error) *error = [NSString stringWithFormat:@"BeginAuthSessionViaQR failed (%d)", eresult];
        return nil;
    }
    uint64_t cid = [s[@1] unsignedLongLongValue];
    NSData *rid = s[@3];
    NSString *ch = PBStr(s[@2]);
    if (!cid || !rid || !ch) { if (error) *error = @"Incomplete Steam QR session"; return nil; }
    if (onChallenge) onChallenge(ch);
    return PollToken(cid, rid, MAX(1.0, [s[@4] doubleValue] ?: 5.0), timeout, ch, onChallenge, error);
}

static NSData *DERInt(NSString *hex) {
    NSMutableData *v = [NSMutableData data];
    for (NSUInteger i = 0; i + 1 < hex.length; i += 2) {
        unsigned b; sscanf([hex substringWithRange:NSMakeRange(i, 2)].UTF8String, "%2x", &b);
        uint8_t byte = (uint8_t)b; [v appendBytes:&byte length:1];
    }
    while (v.length > 1 && ((uint8_t *)v.bytes)[0] == 0) [v replaceBytesInRange:NSMakeRange(0, 1) withBytes:NULL length:0];
    if (v.length && (((uint8_t *)v.bytes)[0] & 0x80)) [v replaceBytesInRange:NSMakeRange(0, 0) withBytes:"\0" length:1];
    return v;
}
static void PutDER(NSMutableData *out, uint8_t tag, NSData *body) {
    [out appendBytes:&tag length:1];
    NSUInteger len = body.length;
    if (len < 128) { uint8_t b = (uint8_t)len; [out appendBytes:&b length:1]; }
    else {
        uint8_t lb[4]; int c = 0;
        for (NSUInteger l = len; l; l >>= 8) lb[c++] = l & 0xff;
        uint8_t b = (uint8_t)(0x80 | c); [out appendBytes:&b length:1];
        for (int i = c - 1; i >= 0; i--) [out appendBytes:&lb[i] length:1];
    }
    [out appendData:body];
}

NSDictionary *AoeSteamPasswordSignIn(NSString *accountName, NSString *password, NSString *deviceName,
                                     NSString *(^askGuardCode)(int codeType),
                                     void (^waitingForMobileApproval)(void), NSString **error) {
    int eresult = 0;
    NSMutableData *kr = [NSMutableData data]; PutStr(kr, 1, accountName);
    NSDictionary *rsa = AuthCall(@"GetPasswordRSAPublicKey", kr, &eresult, error);
    NSString *mod = PBStr(rsa[@1]), *exp = PBStr(rsa[@2]);
    if (!mod.length || !exp.length) { if (error && !*error) *error = @"Steam RSA key unavailable"; return nil; }

    NSMutableData *ints = [NSMutableData data], *der = [NSMutableData data];
    PutDER(ints, 0x02, DERInt(mod)); PutDER(ints, 0x02, DERInt(exp)); PutDER(der, 0x30, ints);
    SecKeyRef key = SecKeyCreateWithData((__bridge CFDataRef)der, (__bridge CFDictionaryRef)@{
        (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeRSA,
        (__bridge id)kSecAttrKeyClass: (__bridge id)kSecAttrKeyClassPublic,
    }, NULL);
    NSData *enc = key ? (__bridge_transfer NSData *)SecKeyCreateEncryptedData(
        key, kSecKeyAlgorithmRSAEncryptionPKCS1, (__bridge CFDataRef)[password dataUsingEncoding:NSUTF8StringEncoding], NULL) : nil;
    if (key) CFRelease(key);
    if (!enc) { if (error) *error = @"Password encryption failed"; return nil; }

    NSMutableData *begin = [NSMutableData data];
    PutStr(begin, 1, deviceName); PutStr(begin, 2, accountName);
    PutStr(begin, 3, [enc base64EncodedStringWithOptions:0]); PutInt(begin, 4, [rsa[@3] unsignedLongLongValue]);
    PutInt(begin, 5, 1); PutInt(begin, 6, 1); PutInt(begin, 7, 1);
    PutStr(begin, 8, @"Client"); PutBytes(begin, 9, BuildDeviceDetails(deviceName));
    NSDictionary *s = AuthCall(@"BeginAuthSessionViaCredentials", begin, &eresult, error);
    if (!s || eresult != 1) {
        if (error) *error = (eresult == 5) ? @"Wrong account name or password." :
                            (eresult == 84) ? @"Too many attempts. Wait a while." :
                            (*error ?: [NSString stringWithFormat:@"Sign-in refused (%d)", eresult]);
        return nil;
    }
    uint64_t cid = [s[@1] unsignedLongLongValue], sid = [s[@5] unsignedLongLongValue];
    NSData *rid = s[@2];
    int codeType = 0; BOOL approval = NO;
    for (NSData *conf in s[@"*4"]) {
        int t = [ParsePB(conf)[@1] intValue];
        if ((t == 3 || t == 2) && !codeType) codeType = t;
        if (t == 4) approval = YES;
    }
    if (approval && waitingForMobileApproval) waitingForMobileApproval();
    if (codeType && askGuardCode) {
        NSString *code = askGuardCode(codeType);
        if (!code.length) { if (error) *error = @"Cancelled"; return nil; }
        NSMutableData *upd = [NSMutableData data];
        PutInt(upd, 1, cid);
        PutVarint(upd, (2 << 3) | 1); [upd appendBytes:&sid length:8];
        PutStr(upd, 3, code); PutInt(upd, 4, (uint64_t)codeType);
        AuthCall(@"UpdateAuthSessionWithSteamGuardCode", upd, &eresult, error);
        if (eresult != 1) { if (error) *error = @"Steam Guard code rejected"; return nil; }
    }
    return PollToken(cid, rid, MAX(1.0, [s[@3] doubleValue] ?: 5.0), 300, nil, nil, error);
}

NSData *AoeSteamQRPNG(NSString *challengeURL, CGFloat pixels) {
    CIFilter *f = [CIFilter filterWithName:@"CIQRCodeGenerator"];
    [f setValue:[challengeURL dataUsingEncoding:NSUTF8StringEncoding] forKey:@"inputMessage"];
    [f setValue:@"M" forKey:@"inputCorrectionLevel"];
    CIImage *code = f.outputImage;
    CGFloat mods = code.extent.size.width + 8.0, sc = MAX(1.0, floor(pixels / mods));
    code = [code imageByApplyingTransform:CGAffineTransformMakeScale(sc, sc)];
    CGRect frame = CGRectInset(code.extent, -4.0 * sc, -4.0 * sc);
    code = [code imageByCompositingOverImage:[[CIImage imageWithColor:CIColor.whiteColor] imageByCroppingToRect:frame]];
    CGImageRef cg = [[CIContext context] createCGImage:code fromRect:frame];
    NSMutableData *png = [NSMutableData data];
    CGImageDestinationRef dst = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)png, CFSTR("public.png"), 1, NULL);
    CGImageDestinationAddImage(dst, cg, NULL);
    CGImageDestinationFinalize(dst);
    CFRelease(dst);
    CGImageRelease(cg);
    return png;
}
