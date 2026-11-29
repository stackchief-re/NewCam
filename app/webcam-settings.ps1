#requires -Version 5.1
<#
  webcam-settings.ps1 — сохранение и восстановление настроек веб-камеры.

  Работает с теми же параметрами, что открываются в OBS кнопкой
  "Настроить видео" (Configure Video): яркость, контраст, насыщенность,
  баланс белого, экспозиция, фокус и т.д.
  Используются KS-свойства (PROPSETID_VIDCAP_VIDEOPROCAMP / CAMERACONTROL) —
  тот же уровень, что и у нативного диалога драйвера.

  Действия:
    list      — список камер
    show      — текущие значения
    save      — сохранить текущие настройки в JSON
    apply     — применить сохранённые настройки (действие по умолчанию)
    check     — только сравнить (код выхода 2 = есть отличия)
    watch     — следить и переприменять при сбросе (Ctrl+C для выхода)

  Примеры:
    .\webcam-settings.ps1 save
    .\webcam-settings.ps1 show
    .\webcam-settings.ps1 apply
    .\webcam-settings.ps1 apply -Device "Brio"
    .\webcam-settings.ps1 watch -Interval 3
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('list', 'show', 'save', 'apply', 'check', 'watch')]
    [string]$Action = 'apply',

    # Часть имени камеры или DevicePath. Пусто = все камеры из файла.
    [string]$Device,

    # Путь к JSON с настройками. По умолчанию — рядом со скриптом.
    [string]$Path,

    [int]$Interval = 5,

    [switch]$Force,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($Path)) {
    $Path = Join-Path -Path (Split-Path -Parent $MyInvocation.MyCommand.Path) -ChildPath 'webcam-settings.json'
}
# при перенаправлении вывода в файл/пайп — пишем UTF-8, в консоли не трогаем
if ([Console]::IsOutputRedirected) { try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { } }


# ---------------------------------------------------------------- interop ---
$cs = @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace WebcamKs
{
    // Доступ к свойствам камеры через IOCTL_KS_PROPERTY на интерфейсе устройства.
    public class KsSession : IDisposable
    {
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sa,
                                         uint disposition, uint flags, IntPtr template);

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool DeviceIoControl(IntPtr h, uint code, IntPtr inBuf, uint inSize,
                                           IntPtr outBuf, uint outSize, out uint ret, IntPtr ov);

        [DllImport("kernel32.dll")]
        static extern bool CloseHandle(IntPtr h);

        const uint GENERIC_READ = 0x80000000, GENERIC_WRITE = 0x40000000;
        const uint FILE_SHARE_READ = 0x1, FILE_SHARE_WRITE = 0x2, OPEN_EXISTING = 3;
        const uint IOCTL_KS_PROPERTY = 0x002F0003;
        const uint TYPE_GET = 1, TYPE_SET = 2;
        const int SZ = 40;   // sizeof(KSPROPERTY_VIDEOPROCAMP_S / KSPROPERTY_CAMERACONTROL_S)

        static readonly Guid GuidProc = new Guid("C6E13360-30AC-11d0-A18C-00A0C9118956");
        static readonly Guid GuidCam = new Guid("C6E13370-30AC-11d0-A18C-00A0C9118956");

        IntPtr handle = IntPtr.Zero;
        IntPtr bufIn = IntPtr.Zero;
        IntPtr bufOut = IntPtr.Zero;

        public string Path { get; private set; }
        public string Name { get; set; }

        public KsSession(string path)
        {
            Path = path;
            handle = CreateFileW(path, GENERIC_READ | GENERIC_WRITE,
                                 FILE_SHARE_READ | FILE_SHARE_WRITE,
                                 IntPtr.Zero, OPEN_EXISTING, 0, IntPtr.Zero);
            if (handle == IntPtr.Zero || handle == new IntPtr(-1))
            {
                handle = IntPtr.Zero;
                throw new Win32Exception(Marshal.GetLastWin32Error(),
                    "Не удалось открыть устройство (возможно, оно занято)");
            }
            bufIn = Marshal.AllocHGlobal(SZ);
            bufOut = Marshal.AllocHGlobal(SZ);
        }

        // 0 = можно открыть, иначе код ошибки Win32
        public static int Probe(string path)
        {
            IntPtr h = CreateFileW(path, GENERIC_READ | GENERIC_WRITE,
                                   FILE_SHARE_READ | FILE_SHARE_WRITE,
                                   IntPtr.Zero, OPEN_EXISTING, 0, IntPtr.Zero);
            if (h == IntPtr.Zero || h == new IntPtr(-1)) return Marshal.GetLastWin32Error();
            CloseHandle(h);
            return 0;
        }

        static void Fill(IntPtr p, int setId, int id, uint type, int value, int flags)
        {
            Guid set = setId == 0 ? GuidProc : GuidCam;
            byte[] g = set.ToByteArray();
            for (int i = 0; i < SZ; i++) Marshal.WriteByte(p, i, 0);
            for (int i = 0; i < 16; i++) Marshal.WriteByte(p, i, g[i]);
            Marshal.WriteInt32(p, 16, id);      // KSPROPERTY.Id
            Marshal.WriteInt32(p, 20, (int)type); // KSPROPERTY.Flags: GET/SET
            Marshal.WriteInt32(p, 24, value);   // KSPROPERTY_VIDEOPROCAMP_S.Value
            Marshal.WriteInt32(p, 28, flags);   // .Flags: 1 = auto, 2 = manual
        }

        // Возвращает [value, flags, caps] или null, если свойство не поддерживается.
        public int[] Get(int setId, int id)
        {
            if (handle == IntPtr.Zero) return null;
            Fill(bufIn, setId, id, TYPE_GET, 0, 0);
            Fill(bufOut, setId, id, TYPE_GET, 0, 0);
            uint ret;
            if (!DeviceIoControl(handle, IOCTL_KS_PROPERTY, bufIn, SZ, bufOut, SZ, out ret, IntPtr.Zero))
                return null;
            return new int[] {
                Marshal.ReadInt32(bufOut, 24),
                Marshal.ReadInt32(bufOut, 28),
                Marshal.ReadInt32(bufOut, 32)
            };
        }

        // 0 = успех, иначе код ошибки Win32
        public int Set(int setId, int id, int value, int flags)
        {
            if (handle == IntPtr.Zero) return 6; // ERROR_INVALID_HANDLE
            Fill(bufIn, setId, id, TYPE_SET, value, flags);
            Fill(bufOut, setId, id, TYPE_SET, value, flags);
            uint ret;
            if (!DeviceIoControl(handle, IOCTL_KS_PROPERTY, bufIn, SZ, bufOut, SZ, out ret, IntPtr.Zero))
                return Marshal.GetLastWin32Error();
            return 0;
        }

        public void Dispose()
        {
            if (bufIn != IntPtr.Zero) { Marshal.FreeHGlobal(bufIn); bufIn = IntPtr.Zero; }
            if (bufOut != IntPtr.Zero) { Marshal.FreeHGlobal(bufOut); bufOut = IntPtr.Zero; }
            if (handle != IntPtr.Zero) { CloseHandle(handle); handle = IntPtr.Zero; }
        }
    }
}
'@

if (-not ('WebcamKs.KsSession' -as [type])) {
    Add-Type -TypeDefinition $cs -Language CSharp -ErrorAction Stop
}

# -------------------------------------------------------------- метаданные --
# id -> человекочитаемое имя для каждого набора свойств
$PropNames = @{
    0 = [ordered]@{ '0' = 'Яркость'; '1' = 'Контрастность'; '2' = 'Оттенок'; '3' = 'Насыщенность'
                    '4' = 'Резкость'; '5' = 'Гамма'; '6' = 'Цветность'; '7' = 'Баланс белого'
                    '8' = 'Компенсация засветки'; '9' = 'Усиление'; '13' = 'Частота линии питания' }
    1 = [ordered]@{ '0' = 'Панорама'; '1' = 'Наклон'; '2' = 'Поворот'; '3' = 'Зум'
                    '4' = 'Экспозиция'; '5' = 'Диафрагма'; '6' = 'Фокус' }
}

# Какие id опрашивать. 10-12 (цифровой зум и компонентный баланс белого) намеренно
# пропущены: у них другая структура буфера, а в диалоге драйвера их всё равно нет.
# 13 — частота линии питания (50/60 Гц), она в диалоге есть.
$KsIds = @{ 0 = @(0..9) + 13; 1 = @(0..6) }

$KsCategories = @(
    '{e5323777-f976-4f5b-9b55-b94699c46e44}',   # KSCATEGORY_VIDEO_CAMERA
    '{65e8773d-8f56-11d0-a3b9-00a0c9223196}'    # KSCATEGORY_CAPTURE
)

# ------------------------------------------------------------------ helpers --
function Get-Cameras {
    $found = @()

    $devices = @()
    try { $devices = @(Get-PnpDevice -Class Camera, Image -Status OK -ErrorAction Stop) }
    catch {
        $devices = @(Get-CimInstance Win32_PnPEntity -ErrorAction SilentlyContinue |
            Where-Object { $_.PNPClass -in 'Camera', 'Image' })
    }

    foreach ($d in $devices) {
        $inst = $d.InstanceId
        if (-not $inst) { $inst = $d.PNPDeviceID }
        if (-not $inst) { continue }

        $name = $d.FriendlyName
        if (-not $name) { $name = $d.Name }
        if (-not $name) { $name = $inst }

        $base = '\\?\' + ($inst.ToLowerInvariant() -replace '\\', '#')
        foreach ($cat in $KsCategories) {
            $p = $base + '#' + $cat + '\global'
            if ([WebcamKs.KsSession]::Probe($p) -eq 0) {
                $found += [pscustomobject]@{ Name = $name; InstanceId = $inst; Path = $p }
                break
            }
        }
    }
    return $found
}

function Get-PropList {
    param([string]$Path)

    $session = [WebcamKs.KsSession]::new($Path)
    try {
        $list = @()
        foreach ($setId in 0, 1) {
            $ids = $KsIds[$setId]
            foreach ($id in $ids) {
                $r = $session.Get($setId, $id)
                if ($null -eq $r) { continue }
                $list += [pscustomobject]@{
                    ctrl  = $setId
                    id    = $id
                    name  = $PropNames[$setId]["$id"]
                    value = $r[0]
                    flags = $r[1]
                    caps  = $r[2]
                }
            }
        }
        return $list
    }
    finally { $session.Dispose() }
}

function Format-Mode {
    param([int]$Flags)
    if ($Flags -eq 1) { 'авто' }
    elseif ($Flags -eq 2) { 'вручную' }
    elseif ($Flags -eq 0) { '—' }
    else { "флаг $Flags" }
}

# Частота линии питания хранится числом (1 = 50 Гц, 2 = 60 Гц), показываем словами.
function Format-Value {
    param($Ctrl, $Id, $Value)
    if ($Ctrl -eq 0 -and $Id -eq 13) {
        switch ([int]$Value) {
            0 { return 'выкл' }
            1 { return '50 Гц' }
            2 { return '60 Гц' }
            3 { return 'авто' }
        }
    }
    return $Value
}

function Format-Caps {
    param([int]$Caps)
    $parts = @()
    if ($Caps -band 1) { $parts += 'авто' }
    if ($Caps -band 2) { $parts += 'вручную' }
    if ($parts.Count -eq 0) { "0x{0:X}" -f $Caps } else { $parts -join '/' }
}

function Show-Props {
    param($Props)
    $Props | Format-Table -AutoSize `
        @{ n = 'Параметр'; e = { $_.name } },
        @{ n = 'Значение'; e = { Format-Value $_.ctrl $_.id $_.value } },
        @{ n = 'Режим'; e = { Format-Mode $_.flags } },
        @{ n = 'Доступно'; e = { Format-Caps $_.caps } }
}

function Read-SettingsFile {
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Файл настроек не найден: $Path`nСначала сохраните настройки:  .\webcam-settings.ps1 save"
    }
    Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Select-Camera {
    param($Saved, $Available)

    # 1) точное совпадение по InstanceId, 2) по имени, 3) по пути
    foreach ($a in $Available) { if ($a.InstanceId -eq $Saved.instanceId) { return $a } }
    foreach ($a in $Available) { if ($Saved.name -and $a.Name -like "*$($Saved.name)*") { return $a } }
    foreach ($a in $Available) { if ($a.Path -eq $Saved.path) { return $a } }
    return $null
}

function Test-DeviceFilter {
    param($Camera)
    if (-not $Device) { return $true }
    if ($Camera.Path -eq $Device) { return $true }
    if ($Camera.Name -like "*$Device*") { return $true }
    return $false
}

# Сравнение сохранённого и текущего; возвращает список изменений.
function Get-Diff {
    param($SavedProps, $CurrentProps)

    $current = @{}
    foreach ($p in $CurrentProps) { $current["$($p.ctrl)|$($p.id)"] = $p }

    $diff = @()
    foreach ($sp in @($SavedProps)) {
        $cur = $current["$($sp.ctrl)|$($sp.id)"]
        if (-not $cur) { continue }                      # параметр пропал — не наша проблема

        $savedFlags = [int]$sp.flags
        $savedValue = [int]$sp.value

        # в авто-режиме значение меняется само — смотрим только на режим
        $valueDiffers = ($savedFlags -ne 1) -and ($cur.value -ne $savedValue)
        $flagsDiffer = ($cur.flags -ne $savedFlags)

        if ($Force -or $valueDiffers -or $flagsDiffer) {
            $diff += [pscustomobject]@{
                ctrl  = [int]$sp.ctrl
                id    = [int]$sp.id
                name  = $sp.name
                from  = $cur.value
                to    = $savedValue
                mode  = Format-Mode $savedFlags
                flags = $savedFlags
                bad   = $false
            }
        }
    }
    # сначала ручные значения, потом авто-режимы
    return @($diff | Sort-Object { if ($_.flags -eq 1) { 1 } else { 0 } })
}

# ---------------------------------------------------------------- действия ---
switch ($Action) {

    'list' {
        $cams = @(Get-Cameras)
        if ($cams.Count -eq 0) { Write-Warning 'Камеры не найдены.'; exit 1 }
        $i = 0
        foreach ($c in $cams) {
            $i++
            Write-Host ("{0}. {1}" -f $i, $c.Name)
            Write-Host ("   {0}" -f $c.InstanceId) -ForegroundColor DarkGray
        }
        exit 0
    }

    'show' {
        $cams = @(Get-Cameras | Where-Object { Test-DeviceFilter $_ })
        if ($cams.Count -eq 0) { Write-Warning 'Камера не найдена.'; exit 1 }

        foreach ($cam in $cams) {
            Write-Host ("Камера: {0}" -f $cam.Name) -ForegroundColor Cyan
            Write-Host ''
            $props = @(Get-PropList -Path $cam.Path)
            if ($props.Count -eq 0) { Write-Warning '  Устройство не отдало ни одной настройки.'; continue }
            Show-Props @($props | Where-Object ctrl -eq 0)
            Show-Props @($props | Where-Object ctrl -eq 1)
        }
        exit 0
    }

    'save' {
        $cams = @(Get-Cameras | Where-Object { Test-DeviceFilter $_ })
        if ($cams.Count -eq 0) { throw 'Камера не найдена.' }

        $saved = @()
        foreach ($cam in $cams) {
            $props = @()
            foreach ($p in (Get-PropList -Path $cam.Path)) {
                $props += [ordered]@{
                    ctrl = $p.ctrl; id = $p.id; name = $p.name
                    value = $p.value; flags = $p.flags; caps = $p.caps
                }
            }
            if ($props.Count -eq 0) {
                Write-Warning ("{0}: нет доступных настроек" -f $cam.Name)
                continue
            }
            Write-Host ("Сохранено {0} параметров: {1}" -f $props.Count, $cam.Name) -ForegroundColor Green
            $saved += [ordered]@{
                name = $cam.Name; instanceId = $cam.InstanceId; path = $cam.Path; props = $props
            }
        }

        if ($saved.Count -eq 0) { throw 'Нечего сохранять.' }

        if (Test-Path -LiteralPath $Path) {
            Copy-Item -LiteralPath $Path -Destination ($Path + '.bak') -Force
        }

        [ordered]@{
            version = 2
            saved   = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            devices = $saved
        } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $Path -Encoding UTF8

        Write-Host ("Файл: {0}" -f $Path) -ForegroundColor DarkGray
        exit 0
    }

    'apply' { $doApply = $true }
    'check' { $doApply = $false }
    'watch' { $doApply = $true; $looping = $true }
}

# ------------------------------------------------- apply / check / watch -----
$config = Read-SettingsFile

function Invoke-OnePass {
    param([bool]$Apply, [bool]$VerboseOutput)

    $changed = 0
    $failed = 0
    $available = $null

    foreach ($savedCam in @($config.devices)) {
        if ($Device) {
            if (-not ($savedCam.name -like "*$Device*" -or $savedCam.path -eq $Device)) { continue }
        }

        if ($null -eq $available) { $available = @(Get-Cameras) }
        $cam = Select-Camera -Saved $savedCam -Available $available

        if (-not $cam) {
            Write-Warning ("{0}: камера не найдена" -f $savedCam.name)
            $failed++
            continue
        }

        $session = $null
        try { $session = [WebcamKs.KsSession]::new($cam.Path) }
        catch {
            Write-Warning ("{0}: {1}" -f $cam.Name, $_.Exception.Message)
            $failed++
            continue
        }

        try {
            $current = @()
            foreach ($setId in 0, 1) {
                $ids = $KsIds[$setId]
                foreach ($id in $ids) {
                    $r = $session.Get($setId, $id)
                    if ($null -eq $r) { continue }
                    $current += [pscustomobject]@{ ctrl = $setId; id = $id; name = $PropNames[$setId]["$id"]; value = $r[0]; flags = $r[1]; caps = $r[2] }
                }
            }

            $diff = @(Get-Diff -SavedProps $savedCam.props -CurrentProps $current)

            if ($diff.Count -eq 0) {
                if ($VerboseOutput) { Write-Host ("{0}: настройки уже совпадают" -f $cam.Name) -ForegroundColor Green }
                continue
            }

            if ($VerboseOutput) { Write-Host ("{0}:" -f $cam.Name) -ForegroundColor Cyan }

            $camChanged = 0
            foreach ($d in $diff) {
                $line = "  {0,-22} {1,6} -> {2,-6} ({3})" -f $d.name,
                    (Format-Value $d.ctrl $d.id $d.from), (Format-Value $d.ctrl $d.id $d.to), $d.mode

                if (-not $Apply) {
                    if ($VerboseOutput) { Write-Host $line -ForegroundColor Yellow }
                    $changed++
                    continue
                }

                $err = $session.Set($d.ctrl, $d.id, $d.to, $d.flags)
                if ($err -eq 0) {
                    if ($VerboseOutput) { Write-Host $line -ForegroundColor Green }
                    $changed++
                    $camChanged++
                }
                else {
                    Write-Warning ("{0}: ошибка записи, код {1}" -f $d.name, $err)
                    $failed++
                }
            }

            if ($Apply -and $camChanged -gt 0) {
                foreach ($d in $diff) {
                    $r = $session.Get($d.ctrl, $d.id)
                    if ($null -eq $r) { continue }
                    if ($r[1] -ne $d.flags -or ($d.flags -ne 1 -and $r[0] -ne $d.to)) {
                        Write-Warning ("{0}: значение не удержалось (сейчас {1}, ожидалось {2})" -f $d.name,
                            (Format-Value $d.ctrl $d.id $r[0]), (Format-Value $d.ctrl $d.id $d.to))
                        $failed++
                    }
                }
            }
        }
        finally { $session.Dispose() }
    }

    return [pscustomobject]@{ Changed = $changed; Failed = $failed }
}

if ($looping) {
    Write-Host ("Слежение за камерой запущено, интервал {0} с. Ctrl+C — выход." -f $Interval) -ForegroundColor Cyan
    while ($true) {
        try {
            $r = Invoke-OnePass -Apply $true -VerboseOutput $true
            if ($r.Changed -gt 0) { Write-Host ("  восстановлено параметров: {0}" -f $r.Changed) -ForegroundColor Green }
        }
        catch { Write-Warning $_.Exception.Message }
        Start-Sleep -Seconds ([Math]::Max(1, $Interval))
    }
}

$result = Invoke-OnePass -Apply $doApply -VerboseOutput (-not $Quiet)

if ($Action -eq 'check') {
    if ($result.Changed -eq 0 -and $result.Failed -eq 0) { exit 0 }
    exit 2
}

if ($result.Changed -eq 0 -and $result.Failed -eq 0 -and -not $Quiet) {
    Write-Host 'Всё уже применено, менять нечего.' -ForegroundColor Green
}

if ($result.Failed -gt 0) { exit 1 }
exit 0