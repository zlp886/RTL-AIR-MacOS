//
//  adsb_demod.c
//  zlpRTL
//
//  2 MS/s 下每位正好 2 个采样点：前半高后半低是 1，反过来是 0。
//  前导码长 8 µs（16 个采样点），在 0、1、3.5、4.5 µs 处各有一个 0.5 µs 的脉冲。
//  检测方法和经典的 dump1090 相同，代码是自己写的。
//

#include "adsb_demod.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#define PREAMBLE_SAMPLES 16
#define FRAME_BITS 112
/// 前导码加整帧的采样点数
#define FULL_SAMPLES (PREAMBLE_SAMPLES + FRAME_BITS * 2)
#define CRC_POLY 0xFFF409u

struct adsb_demod {
    /// (I << 8 | Q) → 幅度 × 256
    uint16_t *magnitude_table;
    uint32_t crc_table[256];
    /// 第 k 位单独出错时的 CRC 余数，用来纠正单比特错误
    uint32_t syndromes[FRAME_BITS];

    /// 幅度缓冲：上次没处理完的尾巴 + 这次的新数据
    uint16_t *magnitude;
    size_t capacity;
    size_t pending;
};

static uint32_t crc_with_table(const uint32_t *table, const uint8_t *frame) {
    uint32_t crc = 0;
    for (int index = 0; index < ADSB_FRAME_BYTES; index++) {
        crc = ((crc << 8) ^ table[((crc >> 16) ^ frame[index]) & 0xFF]) & 0xFFFFFF;
    }
    return crc;
}

static void make_crc_table(uint32_t *table) {
    for (uint32_t value = 0; value < 256; value++) {
        uint32_t crc = value << 16;
        for (int bit = 0; bit < 8; bit++) {
            crc = (crc & 0x800000) ? ((crc << 1) ^ CRC_POLY) : (crc << 1);
            crc &= 0xFFFFFF;
        }
        table[value] = crc;
    }
}

uint32_t adsb_crc(const uint8_t *frame) {
    static uint32_t table[256];
    static int ready = 0;
    if (!ready) {
        make_crc_table(table);
        ready = 1;
    }
    return crc_with_table(table, frame);
}

adsb_demod *adsb_demod_create(void) {
    adsb_demod *demod = calloc(1, sizeof(adsb_demod));
    if (!demod) return NULL;

    demod->magnitude_table = malloc(65536 * sizeof(uint16_t));
    if (!demod->magnitude_table) {
        free(demod);
        return NULL;
    }
    for (int i = 0; i < 256; i++) {
        for (int q = 0; q < 256; q++) {
            double real = i - 127.5;
            double imaginary = q - 127.5;
            // 最大约 180 × 256 = 46000，放得进 16 位
            demod->magnitude_table[(i << 8) | q] = (uint16_t)(sqrt(real * real + imaginary * imaginary) * 256.0);
        }
    }

    make_crc_table(demod->crc_table);
    for (int bit = 0; bit < FRAME_BITS; bit++) {
        uint8_t frame[ADSB_FRAME_BYTES] = {0};
        frame[bit / 8] = (uint8_t)(0x80 >> (bit % 8));
        demod->syndromes[bit] = crc_with_table(demod->crc_table, frame);
    }
    return demod;
}

void adsb_demod_destroy(adsb_demod *demod) {
    if (!demod) return;
    free(demod->magnitude_table);
    free(demod->magnitude);
    free(demod);
}

/// 位置 m 处是否像一个前导码。
static int looks_like_preamble(const uint16_t *m) {
    // 四个脉冲比两边高，脉冲之间是低的
    if (!(m[0] > m[1] && m[1] < m[2] && m[2] > m[3] && m[3] < m[0] &&
          m[4] < m[0] && m[5] < m[0] && m[6] < m[0] &&
          m[7] > m[8] && m[8] < m[9] && m[9] > m[6])) {
        return 0;
    }
    // 脉冲之间和前导码后面的空档必须明显低于脉冲的平均高度
    int high = ((int)m[0] + m[2] + m[7] + m[9]) / 6;
    if (m[4] >= high || m[5] >= high) return 0;
    if (m[11] >= high || m[12] >= high || m[13] >= high || m[14] >= high) return 0;
    return 1;
}

/// 从 m（紧跟前导码之后）切出一帧并校验。成功返回 1，corrected 表示是否纠过一位。
static int decode_frame(const adsb_demod *demod, const uint16_t *m, uint8_t *frame, int *corrected) {
    memset(frame, 0, ADSB_FRAME_BYTES);
    for (int bit = 0; bit < FRAME_BITS; bit++) {
        if (m[bit * 2] > m[bit * 2 + 1]) {
            frame[bit / 8] |= (uint8_t)(0x80 >> (bit % 8));
        }
    }

    // 只要 ADS-B（DF17）和 TIS-B（DF18），其他 Mode S 应答的校验方式不同
    int format = frame[0] >> 3;
    if (format != 17 && format != 18) return 0;

    *corrected = 0;
    uint32_t remainder = crc_with_table(demod->crc_table, frame);
    if (remainder == 0) return 1;

    // 余数正好等于某一位出错的特征值时，把那一位翻回来。前 5 位是报文类型，不纠
    for (int bit = 5; bit < FRAME_BITS; bit++) {
        if (demod->syndromes[bit] == remainder) {
            frame[bit / 8] ^= (uint8_t)(0x80 >> (bit % 8));
            *corrected = 1;
            return 1;
        }
    }
    return 0;
}

size_t adsb_demod_process(adsb_demod *demod, const uint8_t *iq, size_t byte_count,
                          uint8_t *records, size_t max_records) {
    if (!demod || !iq) return 0;
    size_t sample_count = byte_count / 2;
    if (sample_count == 0) return 0;

    size_t total = demod->pending + sample_count;
    if (total > demod->capacity) {
        uint16_t *grown = realloc(demod->magnitude, total * sizeof(uint16_t));
        if (!grown) return 0;
        demod->magnitude = grown;
        demod->capacity = total;
    }

    uint16_t *magnitude = demod->magnitude;
    const uint16_t *table = demod->magnitude_table;
    uint16_t *destination = magnitude + demod->pending;
    for (size_t index = 0; index < sample_count; index++) {
        destination[index] = table[((unsigned)iq[index * 2] << 8) | iq[index * 2 + 1]];
    }

    size_t found = 0;
    size_t position = 0;
    while (position + FULL_SAMPLES <= total) {
        const uint16_t *m = magnitude + position;
        uint8_t frame[ADSB_FRAME_BYTES];
        int corrected = 0;
        if (looks_like_preamble(m) && decode_frame(demod, m + PREAMBLE_SAMPLES, frame, &corrected)) {
            if (records && found < max_records) {
                uint8_t *record = records + found * ADSB_RECORD_BYTES;
                memcpy(record, frame, ADSB_FRAME_BYTES);
                record[14] = (uint8_t)corrected;
                record[15] = 0;
                found++;
            }
            // 这一帧占用的采样点不用再查
            position += FULL_SAMPLES;
        } else {
            position++;
        }
    }

    // 剩下不够一整帧的留到下次
    demod->pending = total - position;
    memmove(magnitude, magnitude + position, demod->pending * sizeof(uint16_t));
    return found;
}
