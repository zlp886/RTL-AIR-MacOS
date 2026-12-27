//
//  adsb_demod.h
//  zlpRTL
//
//  ADS-B（1090 MHz，Mode S 扩展报文）解调：从 2 MS/s 的 IQ 里找出 112 位的报文。
//  这段必须逐个采样点判断，没法用 vDSP，Swift 的 Debug 版又跟不上，所以用 C 写。
//

#ifndef adsb_demod_h
#define adsb_demod_h

#include <stddef.h>
#include <stdint.h>

/// 一帧报文的字节数（112 位）
#define ADSB_FRAME_BYTES 14
/// 输出缓冲里每帧占的字节数：14 字节报文 + 1 字节"是否纠过错" + 1 字节保留
#define ADSB_RECORD_BYTES 16

typedef struct adsb_demod adsb_demod;

adsb_demod *adsb_demod_create(void);
void adsb_demod_destroy(adsb_demod *demod);

/// 处理一段交错的无符号 8 位 IQ（采样率必须是 2 MS/s），跨调用保持连续。
/// 只输出校验通过的 DF17 / DF18 报文，写进 records，每帧 ADSB_RECORD_BYTES 字节。
/// @return 写入的帧数，最多 max_records，多出的丢弃
size_t adsb_demod_process(adsb_demod *demod, const uint8_t *iq, size_t byte_count,
                          uint8_t *records, size_t max_records);

/// 整帧的 CRC-24 余数，0 表示校验通过。
uint32_t adsb_crc(const uint8_t *frame);

#endif
