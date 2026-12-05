// dsdtload — hand the firmware a different DSDT, just before Windows starts.
//
// A machine whose ACPI description has no MMIO window above 4 GiB cannot be
// given a large BAR from the UEFI Shell: Windows builds its PCI resource pool
// from _CRS and puts the BAR back inside it. There is no pci=nocrs for
// Windows. The only way through is to change what _CRS says.
//
// This copies a patched DSDT into ACPI reclaim memory and points the FADT at
// it. Nothing is written to flash. The firmware image is untouched, and a
// power cycle restores the machine exactly as it was.
//
//   Shell> dsdtload.efi
//   Shell> rebar.nsh
//   Shell> fs1:\EFI\Microsoft\Boot\bootmgfw.efi
//
// It reads dsdt.aml from the root of the volume it was launched from, so the
// patched table can be regenerated without rebuilding this program.

typedef unsigned char       UINT8;
typedef unsigned short      UINT16, CHAR16;
typedef unsigned int        UINT32;
typedef unsigned long long  UINT64, UINTN, EFI_STATUS;
typedef void               *EFI_HANDLE;

#define EFI_SUCCESS 0ULL
#define EFIERR(n)   (0x8000000000000000ULL | (n))

typedef struct { UINT32 D1; UINT16 D2, D3; UINT8 D4[8]; } EFI_GUID;

static const EFI_GUID ACPI20_GUID =
    {0x8868e871,0xe4f1,0x11d3,{0xbc,0x22,0x00,0x80,0xc7,0x3c,0x88,0x81}};
static const EFI_GUID ACPI10_GUID =
    {0xeb9d2d30,0x2d88,0x11d3,{0x9a,0x16,0x00,0x90,0x27,0x3f,0xc1,0x4d}};
static const EFI_GUID LOADED_IMAGE_GUID =
    {0x5b1b31a1,0x9562,0x11d2,{0x8e,0x3f,0x00,0xa0,0xc9,0x69,0x72,0x3b}};
static const EFI_GUID DEVPATH_GUID =
    {0x09576e91,0x6d3f,0x11d2,{0x8e,0x39,0x00,0xa0,0xc9,0x69,0x72,0x3b}};
static const EFI_GUID SIMPLE_FS_GUID =
    {0x964e5b22,0x6459,0x11d2,{0x8e,0x39,0x00,0xa0,0xc9,0x69,0x72,0x3b}};

// 24 bytes exactly: everything after it in the service tables depends on that.
typedef struct {
    UINT64 Signature;
    UINT32 Revision, HeaderSize, CRC32, Reserved;
} EFI_TABLE_HEADER;
typedef struct { EFI_GUID VendorGuid; void *VendorTable; } EFI_CONFIGURATION_TABLE;

typedef struct {
    void *Reset;
    EFI_STATUS (*OutputString)(void *This, CHAR16 *S);
} SIMPLE_TEXT_OUT;

typedef struct _EFI_FILE {
    UINT64 Revision;
    EFI_STATUS (*Open)(struct _EFI_FILE *, struct _EFI_FILE **, CHAR16 *,
                       UINT64, UINT64);
    EFI_STATUS (*Close)(struct _EFI_FILE *);
    void *Delete;
    EFI_STATUS (*Read)(struct _EFI_FILE *, UINTN *, void *);
    void *Write;
    EFI_STATUS (*GetPosition)(struct _EFI_FILE *, UINT64 *);
    EFI_STATUS (*SetPosition)(struct _EFI_FILE *, UINT64);
} EFI_FILE;

typedef struct {
    UINT64 Revision;
    EFI_STATUS (*OpenVolume)(void *This, EFI_FILE **Root);
} SIMPLE_FS;

typedef struct {
    UINT32 Revision;
    EFI_HANDLE ParentHandle;
    void *SystemTable;
    EFI_HANDLE DeviceHandle;
} LOADED_IMAGE;

typedef struct {
    EFI_TABLE_HEADER Hdr;
    void *RaiseTPL, *RestoreTPL;
    EFI_STATUS (*AllocatePages)(UINTN Type, UINTN MemType, UINTN Pages,
                                UINT64 *Memory);
    void *FreePages, *GetMemoryMap, *AllocatePool, *FreePool;
    void *CreateEvent, *SetTimer, *WaitForEvent, *SignalEvent, *CloseEvent,
         *CheckEvent;
    void *InstallProtocolInterface, *ReinstallProtocolInterface,
         *UninstallProtocolInterface;
    EFI_STATUS (*HandleProtocol)(EFI_HANDLE, const EFI_GUID *, void **);
    void *Reserved, *RegisterProtocolNotify, *LocateHandle, *LocateDevicePath,
         *InstallConfigurationTable;
    EFI_STATUS (*LoadImage)(UINT8 BootPolicy, EFI_HANDLE Parent,
                            void *DevicePath, void *Src, UINTN SrcSize,
                            EFI_HANDLE *Image);
    EFI_STATUS (*StartImage)(EFI_HANDLE Image, UINTN *ExitDataSize,
                             CHAR16 **ExitData);
    void *Exit, *UnloadImage, *ExitBootServices, *GetNextMonotonicCount,
         *Stall, *SetWatchdogTimer, *ConnectController, *DisconnectController,
         *OpenProtocol, *CloseProtocol, *OpenProtocolInformation,
         *ProtocolsPerHandle;
    EFI_STATUS (*LocateHandleBuffer)(UINTN SearchType, const EFI_GUID *Proto,
                                     void *Key, UINTN *No, EFI_HANDLE **Buf);
} BOOT_SERVICES;

typedef struct {
    EFI_TABLE_HEADER Hdr;
    CHAR16 *FirmwareVendor;
    UINT32 FirmwareRevision;
    EFI_HANDLE ConsoleInHandle;
    void *ConIn;
    EFI_HANDLE ConsoleOutHandle;
    SIMPLE_TEXT_OUT *ConOut;
    EFI_HANDLE StandardErrorHandle;
    void *StdErr;
    void *RuntimeServices;
    BOOT_SERVICES *BootServices;
    UINTN NumberOfTableEntries;
    EFI_CONFIGURATION_TABLE *ConfigurationTable;
} SYSTEM_TABLE;

#define AllocateAnyPages   0
#define EfiACPIReclaimMemory 9

static SYSTEM_TABLE *ST;

static void put(CHAR16 *s) { ST->ConOut->OutputString(ST->ConOut, s); }

static void puthex(UINT64 v, int digits)
{
    CHAR16 b[19];
    int i = 0;
    b[i++] = '0'; b[i++] = 'x';
    for (int s = (digits - 1) * 4; s >= 0; s -= 4) {
        UINT8 n = (v >> s) & 0xF;
        b[i++] = n < 10 ? (CHAR16)('0' + n) : (CHAR16)('A' + n - 10);
    }
    b[i] = 0;
    put(b);
}

static void putdec(UINT64 v)
{
    CHAR16 b[21];
    int i = 20;
    b[i] = 0;
    if (!v) b[--i] = '0';
    while (v) { b[--i] = (CHAR16)('0' + v % 10); v /= 10; }
    put(&b[i]);
}

static int sigeq(const UINT8 *p, const char *s)
{
    for (int i = 0; i < 4; i++) if (p[i] != (UINT8)s[i]) return 0;
    return 1;
}

static int guideq(const EFI_GUID *a, const EFI_GUID *b)
{
    const UINT8 *x = (const UINT8 *)a, *y = (const UINT8 *)b;
    for (int i = 0; i < 16; i++) if (x[i] != y[i]) return 0;
    return 1;
}

static UINT8 sum8(const UINT8 *p, UINTN n)
{
    UINT8 s = 0;
    while (n--) s = (UINT8)(s + *p++);
    return s;
}

// Unaligned access: ACPI tables are packed and not guaranteed aligned.
static UINT32 rd32(const UINT8 *p)
{
    return (UINT32)p[0] | ((UINT32)p[1] << 8) | ((UINT32)p[2] << 16)
         | ((UINT32)p[3] << 24);
}
static UINT64 rd64(const UINT8 *p)
{
    return (UINT64)rd32(p) | ((UINT64)rd32(p + 4) << 32);
}
static void wr32(UINT8 *p, UINT32 v)
{
    p[0] = (UINT8)v; p[1] = (UINT8)(v >> 8);
    p[2] = (UINT8)(v >> 16); p[3] = (UINT8)(v >> 24);
}
static void wr64(UINT8 *p, UINT64 v)
{
    wr32(p, (UINT32)v); wr32(p + 4, (UINT32)(v >> 32));
}


// The FADT is reachable from either root table; find whichever exists.
// A firmware may publish two root tables and two separate FADT copies, and
// two RSDPs besides. Patching only the one this program happens to find first
// leaves whatever the OS actually reads untouched, so collect them all.
#define MAXFADT 8
static UINT8 *fadts[MAXFADT];
static UINTN nfadt;

static void add_fadt(UINT8 *e)
{
    if (!e || !sigeq(e, "FACP")) return;
    for (UINTN i = 0; i < nfadt; i++) if (fadts[i] == e) return;
    if (nfadt < MAXFADT) fadts[nfadt++] = e;
}

// Addresses on this class of machine all sit below 4 GiB; print the short form
// unless something really is high, so a screenful stays readable.
static void putaddr(UINT64 v) { puthex(v, (v >> 32) ? 16 : 8); }

#define MAXRSDP 12
static UINT8 *rsdps[MAXRSDP];
static UINTN nrsdp;

// scanned != 0 means the pointer came from sweeping raw memory, where a stray
// signature match is possible, so the checksum has to agree. A pointer handed
// over by the firmware is taken as given: some firmware ships an RSDP whose
// checksum is wrong, and rejecting it here would skip the one the OS uses.
static void scan_rsdp(UINT8 *rsdp, CHAR16 *src, int scanned)
{
    if (!rsdp) return;
    for (int i = 0; i < 8; i++)
        if (rsdp[i] != (UINT8)"RSD PTR "[i]) return;
    if (scanned && sum8(rsdp, 20)) return;
    for (UINTN i = 0; i < nrsdp; i++) if (rsdps[i] == rsdp) return;
    if (nrsdp < MAXRSDP) rsdps[nrsdp++] = rsdp;

    put(L" RSDP "); putaddr((UINT64)rsdp);
    put(L" r"); putdec(rsdp[15]);
    put(L" R="); putaddr(rd32(rsdp + 16));
    put(L" X="); putaddr(rsdp[15] >= 2 ? rd64(rsdp + 24) : 0);
    put(L" "); put(src);
    if (sum8(rsdp, 20)) put(L" cks!");
    put(L"\r\n");

    UINT64 xsdt = rd64(rsdp + 24);
    if (rsdp[15] >= 2 && xsdt) {
        UINT8 *x = (UINT8 *)xsdt;
        if (sigeq(x, "XSDT")) {
            UINT32 len = rd32(x + 4);
            for (UINT32 o = 36; o + 8 <= len; o += 8)
                add_fadt((UINT8 *)rd64(x + o));
        }
    }
    UINT32 rsdt = rd32(rsdp + 16);
    if (rsdt) {
        UINT8 *r = (UINT8 *)(UINT64)rsdt;
        if (sigeq(r, "RSDT")) {
            UINT32 len = rd32(r + 4);
            for (UINT32 o = 36; o + 4 <= len; o += 4)
                add_fadt((UINT8 *)(UINT64)rd32(r + o));
        }
    }
}

// The EFI configuration table is the documented place to look, but firmware is
// free to leave a second root pointer in the legacy area, and an OS is free to
// prefer that one. Those tables are what this sweep is after.
static void scan_legacy(void)
{
    UINT64 ebda = (UINT64)(*(volatile UINT16 *)(UINTN)0x40E) << 4;
    if (ebda >= 0x80000 && ebda < 0xA0000)
        for (UINT64 a = ebda; a < ebda + 0x400; a += 16)
            scan_rsdp((UINT8 *)a, L"ebda", 1);

    for (UINT64 a = 0xE0000; a < 0x100000; a += 16)
        scan_rsdp((UINT8 *)a, L"legacy", 1);
}

static void scan_all(void)
{
    EFI_CONFIGURATION_TABLE *t = ST->ConfigurationTable;
    for (UINTN i = 0; i < ST->NumberOfTableEntries; i++)
        if (guideq(&t[i].VendorGuid, &ACPI20_GUID) ||
            guideq(&t[i].VendorGuid, &ACPI10_GUID))
            scan_rsdp((UINT8 *)t[i].VendorTable, L"cfgtbl", 0);

    scan_legacy();
}

static EFI_STATUS read_file(EFI_HANDLE img, CHAR16 *name, UINT8 **out, UINTN *size)
{
    BOOT_SERVICES *BS = ST->BootServices;
    LOADED_IMAGE *li;
    SIMPLE_FS *fs;
    EFI_FILE *root, *f;
    EFI_STATUS r;
    UINT64 end;

    r = BS->HandleProtocol(img, &LOADED_IMAGE_GUID, (void **)&li);
    if (r) return r;
    r = BS->HandleProtocol(li->DeviceHandle, &SIMPLE_FS_GUID, (void **)&fs);
    if (r) return r;
    r = fs->OpenVolume(fs, &root);
    if (r) return r;
    r = root->Open(root, &f, name, 1 /* read */, 0);
    if (r) { root->Close(root); return r; }

    f->SetPosition(f, 0xFFFFFFFFFFFFFFFFULL);
    f->GetPosition(f, &end);
    f->SetPosition(f, 0);

    UINT64 pages = (end + 0xFFF) / 0x1000, addr = 0;
    r = BS->AllocatePages(AllocateAnyPages, EfiACPIReclaimMemory, pages, &addr);
    if (r) { f->Close(f); root->Close(root); return r; }

    UINTN n = (UINTN)end;
    r = f->Read(f, &n, (void *)addr);
    f->Close(f);
    root->Close(root);
    if (r) return r;
    if (n != end) return EFIERR(3);

    *out = (UINT8 *)addr;
    *size = n;
    return EFI_SUCCESS;
}

// ---------------------------------------------------------------- chain ---
// Returning to the shell and typing the boot manager's name is one step too
// many on firmware that re-initialises itself between applications: whatever
// was written to configuration space or to the ACPI tables is gone by the
// time Windows looks. Loading it from here keeps the machine in the state
// this program just put it in.

static UINTN dplen(const UINT8 *dp)          // bytes up to and including END
{
    UINTN n = 0;
    for (;;) {
        UINT8 type = dp[n];
        UINT16 len = (UINT16)(dp[n + 2] | (dp[n + 3] << 8));
        if (len < 4) return 0;
        n += len;
        if (type == 0x7F) return n;          // END_DEVICE_PATH
        if (n > 4096) return 0;
    }
}

static UINTN strlen16(const CHAR16 *s) { UINTN n = 0; while (s[n]) n++; return n; }

// volume's device path + a FILEPATH node naming the file inside it
static UINT8 *make_path(UINT8 *vol, const CHAR16 *file, UINT8 *out, UINTN cap)
{
    UINTN vl = dplen(vol);
    if (!vl || vl < 4) return 0;
    vl -= 4;                                  // drop the volume's END node
    UINTN chars = strlen16(file) + 1;
    UINTN node = 4 + chars * 2;
    if (vl + node + 4 > cap) return 0;

    for (UINTN i = 0; i < vl; i++) out[i] = vol[i];
    UINT8 *p = out + vl;
    p[0] = 0x04;                              // MEDIA_DEVICE_PATH
    p[1] = 0x04;                              // MEDIA_FILEPATH_DP
    p[2] = (UINT8)node; p[3] = (UINT8)(node >> 8);
    for (UINTN i = 0; i < chars; i++) {
        p[4 + i * 2]     = (UINT8)file[i];
        p[4 + i * 2 + 1] = (UINT8)(file[i] >> 8);
    }
    p += node;
    p[0] = 0x7F; p[1] = 0xFF; p[2] = 4; p[3] = 0;   // END
    return out;
}

static UINT8 pathbuf[1024];

// Try every filesystem for the Windows boot manager, then hand control over.
static EFI_STATUS chain_windows(EFI_HANDLE self)
{
    BOOT_SERVICES *BS = ST->BootServices;
    EFI_HANDLE *handles = 0;
    UINTN count = 0;
    CHAR16 *WINPATH = L"\\EFI\\Microsoft\\Boot\\bootmgfw.efi";

    EFI_STATUS r = BS->LocateHandleBuffer(2 /* ByProtocol */, &SIMPLE_FS_GUID,
                                          0, &count, &handles);
    if (r) return r;

    for (UINTN i = 0; i < count; i++) {
        SIMPLE_FS *fs; EFI_FILE *root, *f;
        if (BS->HandleProtocol(handles[i], &SIMPLE_FS_GUID, (void **)&fs)) continue;
        if (fs->OpenVolume(fs, &root)) continue;
        if (root->Open(root, &f, WINPATH, 1, 0)) { root->Close(root); continue; }
        f->Close(f); root->Close(root);

        UINT8 *vol;
        if (BS->HandleProtocol(handles[i], &DEVPATH_GUID, (void **)&vol)) continue;
        if (!make_path(vol, WINPATH, pathbuf, sizeof pathbuf)) continue;

        EFI_HANDLE img = 0;
        r = BS->LoadImage(0, self, pathbuf, 0, 0, &img);
        if (r) continue;
        put(L"  starting the Windows boot manager\r\n");
        return BS->StartImage(img, 0, 0);
    }
    put(L"  no \\EFI\\Microsoft\\Boot\\bootmgfw.efi on any filesystem\r\n");
    return EFIERR(14);
}

// Marking the firmware's own DSDT where it already sits, without moving any
// pointer to it, separates two failure modes that look identical from the OS
// side. If the OS later reports this mark, it read the stock table at its
// original address and only the pointer we changed went back. If it reports
// the untouched original revision instead, the table itself was rebuilt or
// restored underneath us, which is a different problem entirely.
#define STOCK_MARK 0x20261206u
#define MAXSTAMP 8
static UINT8 *stamped[MAXSTAMP];
static UINTN nstamp;

static void stamp_stock(UINT64 a)
{
    if (!a || !sigeq((UINT8 *)a, "DSDT")) return;
    UINT8 *d = (UINT8 *)a;
    for (UINTN i = 0; i < nstamp; i++) if (stamped[i] == d) return;
    if (nstamp < MAXSTAMP) stamped[nstamp++] = d;

    UINT32 len = rd32(d + 4);
    if (len < 36) return;

    put(L" stock "); putaddr(a);
    put(L" L"); putdec(len);
    put(L" rev="); puthex(rd32(d + 24), 8);

    wr32(d + 24, STOCK_MARK);
    d[9] = 0;
    d[9] = (UINT8)(0x100 - sum8(d, len));

    put(rd32(d + 24) == STOCK_MARK && sum8(d, len) == 0
        ? L" -> marked\r\n" : L" -> MARK FAILED\r\n");
}

EFI_STATUS efi_main(EFI_HANDLE img, SYSTEM_TABLE *st)
{
    ST = st;
    put(L"dsdtload\r\n");

    scan_all();
    if (!nfadt) {
        put(L"  no FADT reachable from any RSDP\r\n");
        return EFIERR(14);
    }

    UINT8 *neu; UINTN nlen;
    EFI_STATUS r = read_file(img, L"dsdt.aml", &neu, &nlen);
    if (r) {
        put(L"  cannot read dsdt.aml from this volume's root\r\n");
        return r;
    }
    if (nlen < 36 || !sigeq(neu, "DSDT")) {
        put(L"  dsdt.aml is not a DSDT\r\n");            return EFIERR(14);
    }
    if (rd32(neu + 4) != (UINT32)nlen) {
        put(L"  dsdt.aml length disagrees with the file\r\n"); return EFIERR(14);
    }
    if (sum8(neu, nlen)) {
        put(L"  dsdt.aml checksum is wrong\r\n");        return EFIERR(14);
    }
    put(L" new  "); putaddr((UINT64)neu);
    put(L" len "); putdec(nlen); put(L"\r\n");

    if ((UINT64)neu >> 32) {
        put(L"  the table landed above 4 GiB; refusing\r\n");
        return EFIERR(14);
    }

    UINTN done = 0;
    for (UINTN i = 0; i < nfadt; i++) {
        UINT8 *f = fadts[i];
        UINT32 flen = rd32(f + 4);
        if (flen < 44) continue;

        UINT64 old = rd32(f + 40);
        if (flen >= 148 && rd64(f + 140)) old = rd64(f + 140);

        put(L" FADT "); putaddr((UINT64)f);
        put(L" L"); putdec(flen);
        put(L" D="); putaddr(old);
        put(L"\r\n");

        stamp_stock(old);

        wr32(f + 40, (UINT32)(UINT64)neu);
        if (flen >= 148) wr64(f + 140, (UINT64)neu);
        f[9] = 0;
        f[9] = (UINT8)(0x100 - sum8(f, flen));

        // A FADT can sit in memory the platform will not let us change. The
        // write would then fail quietly and the OS would read the stock table,
        // so read the field back rather than trusting the store.
        int ok = rd32(f + 40) == (UINT32)(UINT64)neu
              && (flen < 148 || rd64(f + 140) == (UINT64)neu)
              && sum8(f, flen) == 0;
        put(ok ? L" -> OK\r\n" : L" -> WRITE FAILED\r\n");
        if (ok) done++;
    }

    put(L"  patched "); putdec(done); put(L" FADT");
    if (done != 1) put(L"s"); put(L"\r\n");
    if (!done) return EFIERR(14);

    return chain_windows(img);
}
