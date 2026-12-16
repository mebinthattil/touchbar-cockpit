// touchbar-fanctl: Minimal, auditable, strictly-scoped AppleSMC fan control helper for TouchBarCockpit.
// Only allows reading fan status, resetting to macOS Auto, setting Full Blast (hardware F*Mx),
// or setting a target RPM strictly clamped between hardware [F*Mn, F*Mx].
// Cannot write arbitrary SMC keys.

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <ctype.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define KERNEL_INDEX_SMC 2
#define SMC_CMD_READ_BYTES 5
#define SMC_CMD_WRITE_BYTES 6
#define SMC_CMD_READ_KEYINFO 9

typedef struct {
    char major;
    char minor;
    char build;
    char reserved[1];
    uint16_t release;
} SMCKeyData_vers_t;

typedef struct {
    uint16_t version;
    uint16_t length;
    uint32_t cpuPLimit;
    uint32_t gpuPLimit;
    uint32_t memPLimit;
} SMCKeyData_pLimitData_t;

typedef struct {
    uint32_t dataSize;
    uint32_t dataType;
    char dataAttributes;
} SMCKeyData_keyInfo_t;

typedef struct {
    uint32_t key;
    SMCKeyData_vers_t vers;
    SMCKeyData_pLimitData_t pLimitData;
    SMCKeyData_keyInfo_t keyInfo;
    char result;
    char status;
    char data8;
    uint32_t data32;
    uint8_t bytes[32];
} SMCKeyData_t;

static uint32_t FourCC(const char *s) {
    return ((uint32_t)(uint8_t)s[0] << 24) |
           ((uint32_t)(uint8_t)s[1] << 16) |
           ((uint32_t)(uint8_t)s[2] << 8)  |
           ((uint32_t)(uint8_t)s[3]);
}

static int smcKeyInfo(io_connect_t conn, const char *keyStr, SMCKeyData_keyInfo_t *outInfo) {
    SMCKeyData_t in, out;
    memset(&in, 0, sizeof(in));
    memset(&out, 0, sizeof(out));
    in.key = FourCC(keyStr);
    in.data8 = SMC_CMD_READ_KEYINFO;
    size_t sz = sizeof(SMCKeyData_t);
    kern_return_t kr = IOConnectCallStructMethod(conn, KERNEL_INDEX_SMC, &in, sz, &out, &sz);
    if (kr != KERN_SUCCESS || out.result != 0 || out.keyInfo.dataSize == 0) {
        return 0;
    }
    *outInfo = out.keyInfo;
    return 1;
}

static int smcRead(io_connect_t conn, const char *keyStr, SMCKeyData_t *outData) {
    SMCKeyData_keyInfo_t info;
    if (!smcKeyInfo(conn, keyStr, &info)) return 0;

    SMCKeyData_t in;
    memset(&in, 0, sizeof(in));
    memset(outData, 0, sizeof(*outData));
    in.key = FourCC(keyStr);
    in.keyInfo.dataSize = info.dataSize;
    in.data8 = SMC_CMD_READ_BYTES;

    size_t sz = sizeof(SMCKeyData_t);
    kern_return_t kr = IOConnectCallStructMethod(conn, KERNEL_INDEX_SMC, &in, sz, outData, &sz);
    if (kr != KERN_SUCCESS || outData->result != 0) return 0;
    outData->keyInfo = info;
    return 1;
}

static int smcWrite(io_connect_t conn, const char *keyStr, const uint8_t *bytes, uint32_t len, kern_return_t *outKR) {
    SMCKeyData_keyInfo_t info;
    if (!smcKeyInfo(conn, keyStr, &info)) return 0;
    if (info.dataSize != len || len > 32) return 0;

    SMCKeyData_t in, out;
    memset(&in, 0, sizeof(in));
    memset(&out, 0, sizeof(out));
    in.key = FourCC(keyStr);
    in.keyInfo.dataSize = info.dataSize;
    in.data8 = SMC_CMD_WRITE_BYTES;
    memcpy(in.bytes, bytes, len);

    size_t sz = sizeof(SMCKeyData_t);
    kern_return_t kr = IOConnectCallStructMethod(conn, KERNEL_INDEX_SMC, &in, sz, &out, &sz);
    if (outKR) *outKR = kr;
    return (kr == KERN_SUCCESS && out.result == 0) ? 1 : 0;
}

static double decodeNumber(const SMCKeyData_t *d) {
    uint32_t dt = d->keyInfo.dataType;
    if (dt == FourCC("flt ") && d->keyInfo.dataSize == 4) {
        float val = 0.0f;
        memcpy(&val, d->bytes, 4);
        return (double)val;
    }
    if (dt == FourCC("fpe2") && d->keyInfo.dataSize == 2) {
        uint16_t raw = ((uint16_t)d->bytes[0] << 8) | d->bytes[1];
        return (double)raw / 4.0;
    }
    if (dt == FourCC("ui8 ") && d->keyInfo.dataSize == 1) {
        return (double)d->bytes[0];
    }
    if (dt == FourCC("ui16") && d->keyInfo.dataSize == 2) {
        uint16_t raw = ((uint16_t)d->bytes[0] << 8) | d->bytes[1];
        return (double)raw;
    }
    return -1.0;
}

static int writeFanRPM(io_connect_t conn, int fanIndex, double rpm, kern_return_t *outKR) {
    char key[5];
    snprintf(key, sizeof(key), "F%dTg", fanIndex);
    SMCKeyData_keyInfo_t info;
    if (!smcKeyInfo(conn, key, &info)) return 0;

    uint8_t buf[4] = {0};
    if (info.dataType == FourCC("flt ") && info.dataSize == 4) {
        float f = (float)rpm;
        memcpy(buf, &f, 4);
        return smcWrite(conn, key, buf, 4, outKR);
    }
    if (info.dataType == FourCC("fpe2") && info.dataSize == 2) {
        uint16_t raw = (uint16_t)llround(rpm * 4.0);
        buf[0] = (uint8_t)((raw >> 8) & 0xFF);
        buf[1] = (uint8_t)(raw & 0xFF);
        return smcWrite(conn, key, buf, 2, outKR);
    }
    return 0;
}

static int setThermalTestIfPresent(io_connect_t conn, uint8_t val) {
    SMCKeyData_keyInfo_t info;
    if (!smcKeyInfo(conn, "Ftst", &info)) return 1; // Not present on M1/M2 — not needed
    if (info.dataSize != 1) return 1;
    kern_return_t kr = KERN_SUCCESS;
    return smcWrite(conn, "Ftst", &val, 1, &kr);
}

static int writeFanMode(io_connect_t conn, int fanIndex, uint8_t manual, kern_return_t *outKR) {
    char key[5];
    snprintf(key, sizeof(key), "F%dMd", fanIndex);
    SMCKeyData_keyInfo_t info;
    if (smcKeyInfo(conn, key, &info) && info.dataSize == 1) {
        return smcWrite(conn, key, &manual, 1, outKR);
    }
    // Legacy Intel fallback ('FS! ' bitmask)
    SMCKeyData_t cur;
    if (smcRead(conn, "FS! ", &cur) && cur.keyInfo.dataSize == 2) {
        uint16_t mask = ((uint16_t)cur.bytes[0] << 8) | cur.bytes[1];
        if (manual) mask |= (uint16_t)(1u << fanIndex);
        else        mask &= (uint16_t)~(1u << fanIndex);
        uint8_t buf[2] = { (uint8_t)((mask >> 8) & 0xFF), (uint8_t)(mask & 0xFF) };
        return smcWrite(conn, "FS! ", buf, 2, outKR);
    }
    return 0;
}

static void usage(void) {
    fprintf(stderr, "Usage: touchbar-fanctl <status | auto | max | rpm <value>>\n");
}

int main(int argc, char **argv) {
    if (argc < 2) {
        usage();
        return 2;
    }

    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (svc == 0) {
        fprintf(stderr, "error: AppleSMC service unavailable\n");
        return 1;
    }
    io_connect_t conn = 0;
    kern_return_t openKR = IOServiceOpen(svc, mach_task_self(), 0, &conn);
    IOObjectRelease(svc);
    if (openKR != KERN_SUCCESS || conn == 0) {
        fprintf(stderr, "error: IOServiceOpen(AppleSMC) failed (0x%x)\n", openKR);
        return 1;
    }

    SMCKeyData_t dNum;
    int fanCount = 0;
    if (smcRead(conn, "FNum", &dNum)) {
        fanCount = (int)decodeNumber(&dNum);
    }
    if (fanCount <= 0 || fanCount > 4) {
        fprintf(stderr, "error: no controllable fans detected\n");
        IOServiceClose(conn);
        return 1;
    }

    const char *cmd = argv[1];

    if (strcmp(cmd, "status") == 0) {
        SMCKeyData_t dAc, dMn, dMx, dMd, dTg;
        double ac = smcRead(conn, "F0Ac", &dAc) ? decodeNumber(&dAc) : 0.0;
        double mn = smcRead(conn, "F0Mn", &dMn) ? decodeNumber(&dMn) : 0.0;
        double mx = smcRead(conn, "F0Mx", &dMx) ? decodeNumber(&dMx) : 0.0;
        int md = smcRead(conn, "F0Md", &dMd) ? (int)decodeNumber(&dMd) : 0;
        double tg = smcRead(conn, "F0Tg", &dTg) ? decodeNumber(&dTg) : 0.0;
        printf("fans=%d mode=%d actual=%.0f target=%.0f min=%.0f max=%.0f\n",
               fanCount, md, ac, tg, mn, mx);
        IOServiceClose(conn);
        return 0;
    }

    if (strcmp(cmd, "auto") == 0) {
        kern_return_t kr = KERN_SUCCESS;
        int ok = 1;
        for (int i = 0; i < fanCount; i++) {
            if (!writeFanMode(conn, i, 0, &kr)) ok = 0;
        }
        setThermalTestIfPresent(conn, 0);
        IOServiceClose(conn);
        if (!ok) {
            fprintf(stderr, "error: failed to set auto mode (kr=0x%x)\n", kr);
            return 1;
        }
        printf("ok mode=auto\n");
        return 0;
    }

    if (strcmp(cmd, "max") == 0) {
        setThermalTestIfPresent(conn, 1);
        kern_return_t kr = KERN_SUCCESS;
        int ok = 1;
        double appliedMax = 0.0;
        for (int i = 0; i < fanCount; i++) {
            char kMx[5];
            snprintf(kMx, sizeof(kMx), "F%dMx", i);
            SMCKeyData_t dMx;
            double mx = smcRead(conn, kMx, &dMx) ? decodeNumber(&dMx) : 7200.0;
            if (mx < 1000.0 || mx > 10000.0) mx = 7200.0;
            if (!writeFanMode(conn, i, 1, &kr)) ok = 0;
            if (!writeFanRPM(conn, i, mx, &kr)) ok = 0;
            if (i == 0) appliedMax = mx;
        }
        IOServiceClose(conn);
        if (!ok) {
            fprintf(stderr, "error: failed to set max fan speed (kr=0x%x)\n", kr);
            return 1;
        }
        printf("ok mode=max target=%.0f\n", appliedMax);
        return 0;
    }

    if (strcmp(cmd, "rpm") == 0) {
        if (argc < 3) {
            usage();
            IOServiceClose(conn);
            return 2;
        }
        char *endPtr = NULL;
        double requested = strtod(argv[2], &endPtr);
        if (endPtr == argv[2] || *endPtr != '\0' || !isfinite(requested)) {
            fprintf(stderr, "error: invalid RPM value\n");
            IOServiceClose(conn);
            return 2;
        }

        setThermalTestIfPresent(conn, 1);
        kern_return_t kr = KERN_SUCCESS;
        int ok = 1;
        double applied0 = requested;
        for (int i = 0; i < fanCount; i++) {
            char kMn[5], kMx[5];
            snprintf(kMn, sizeof(kMn), "F%dMn", i);
            snprintf(kMx, sizeof(kMx), "F%dMx", i);
            SMCKeyData_t dMn, dMx;
            double mn = smcRead(conn, kMn, &dMn) ? decodeNumber(&dMn) : 1200.0;
            double mx = smcRead(conn, kMx, &dMx) ? decodeNumber(&dMx) : 7200.0;
            if (mn < 0.0) mn = 0.0;
            if (mx <= mn || mx > 10000.0) mx = 7200.0;

            double clamped = requested;
            if (clamped < mn) clamped = mn;
            if (clamped > mx) clamped = mx;

            if (!writeFanMode(conn, i, 1, &kr)) ok = 0;
            if (!writeFanRPM(conn, i, clamped, &kr)) ok = 0;
            if (i == 0) applied0 = clamped;
        }
        IOServiceClose(conn);
        if (!ok) {
            fprintf(stderr, "error: failed to set custom RPM (kr=0x%x)\n", kr);
            return 1;
        }
        printf("ok mode=custom target=%.0f\n", applied0);
        return 0;
    }

    usage();
    IOServiceClose(conn);
    return 2;
}
