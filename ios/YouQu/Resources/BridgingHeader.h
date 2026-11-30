#ifndef YouQuBridgingHeader_h
#define YouQuBridgingHeader_h

/*
 * 暴露给 Swift 的 C 接口：
 * 1. CommonCrypto：ImageDecryptor.swift / TokenProvider.swift 用 CCCrypt 做 AES-128-ECB。
 * 2. Go 短剧核心 C ABI：native/bridge/main.go 用 //export 导出的两个函数。
 *
 * Go 核心通过 `go build -buildmode=c-archive` 编译为 libYouQuDuanju.a，
 * 由 CI 在编译 IPA 前现场生成并链接（见 .github/workflows/ios.yml）。
 * 这里手写函数原型，而不是 #import 生成的 libYouQuDuanju.h——
 * 因为该头文件是 CI 产物、不入库，手写声明可让工程在缺少静态库时也能 xcodegen generate。
 */
#import <CommonCrypto/CommonCrypto.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 向 Go 核心发送 JSON 请求，返回 JSON 字符串（由核心 C.CString 分配）。
/// 调用方必须用 DuanjuFree 释放返回指针。
char *DuanjuRequest(char *input);

/// 释放 DuanjuRequest 返回的字符串内存。
void DuanjuFree(char *value);

#ifdef __cplusplus
}
#endif

#endif /* YouQuBridgingHeader_h */
