#import <Foundation/Foundation.h>
#import "ObjCExceptionCatcher.h"

BOOL HushnoteTryObjC(void (NS_NOESCAPE ^block)(void), NSError * _Nullable * _Nullable outError) {
    @try {
        block();
        return YES;
    } @catch (NSException *exception) {
        if (outError != NULL) {
            NSString *reason = exception.reason.length > 0 ? exception.reason : @"Unknown Objective-C exception.";
            NSString *description = [NSString stringWithFormat:@"%@: %@", exception.name, reason];
            *outError = [NSError errorWithDomain:@"com.hushnote.objc"
                                            code:1
                                        userInfo:@{NSLocalizedDescriptionKey: description}];
        }
        return NO;
    }
}
