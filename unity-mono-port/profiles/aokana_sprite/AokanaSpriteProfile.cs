// Managed runtime profile plugin for PORT_PROFILE=aokana_sprite (compiled into UnityPortRuntime.dll).
// Implements atomic & segment-validated SaveDataIO RealProxy, EngineMain reflection, OpusStream/VorbisStream
// + movie companion audio hot-swap recovery, UIFlow -1000 IME/hotkey guard, UIConfirm focus-loss recovery,
// CG tall-image continuous trackpad scrolling, hot-import UI refresh, and SIGTERM dual save flush.
using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Reflection;
using System.Runtime.Remoting.Messaging;
using System.Runtime.Remoting.Proxies;
using UnityEngine;
using UnityEngine.SceneManagement;

internal sealed class AokanaSaveDataIoProxy : RealProxy
{
    readonly string saveDir;
    readonly string backupDir;
    readonly Func<string, bool> shouldSkipWrite;

    public AokanaSaveDataIoProxy(Type saveDataIoInterface, string saveDirPath, Func<string, bool> skipPredicate)
        : base(saveDataIoInterface)
    {
        saveDir = saveDirPath;
        string parent = Path.GetDirectoryName(saveDir.TrimEnd('/', '\\')) ?? saveDir;
        backupDir = Path.Combine(parent, "Backups");
        shouldSkipWrite = skipPredicate;
        EnsureSaveDir();
    }

    void EnsureSaveDir()
    {
        if (!Directory.Exists(saveDir)) Directory.CreateDirectory(saveDir);
    }

    string FullSavePath(string fn)
    {
        return Path.Combine(saveDir, fn ?? string.Empty);
    }

    static bool IsValidSaveContainer(byte[] data)
    {
        if (data == null || data.Length < 100) return false;
        if (data[0] != (byte)'S' || data[1] != (byte)'a' || data[2] != (byte)'v' || data[3] != (byte)'e' ||
            data[4] != (byte)'D' || data[5] != (byte)'a' || data[6] != (byte)'t' || data[7] != (byte)'a')
        {
            return false;
        }
        int pos = 100;
        while (pos < data.Length)
        {
            if (pos + 12 > data.Length) return false;
            for (int k = 0; k < 4; k++)
            {
                byte c = data[pos + k];
                if (c < 0x20 || c > 0x7E) return false;
            }
            int ulen = BitConverter.ToInt32(data, pos + 8);
            if (ulen < 0 || ulen > data.Length - (pos + 12)) return false;
            pos += 12 + ulen;
        }
        return pos == data.Length;
    }

    void QuarantineCorruptFile(string fullPath, string fn)
    {
        try
        {
            if (!Directory.Exists(backupDir)) Directory.CreateDirectory(backupDir);
            string ts = DateTime.Now.ToString("yyyyMMdd-HHmmss", CultureInfo.InvariantCulture);
            string dst = Path.Combine(backupDir, Path.GetFileName(fn) + ".corrupt-" + ts);
            if (UnityMacNative.AtomicRenameFile(fullPath, dst) != 1)
            {
                File.Copy(fullPath, dst, true);
                File.Delete(fullPath);
            }
            Debug.LogWarning("[AokanaSprite] quarantined corrupted/truncated save file to Backups/: " + dst);
        }
        catch (Exception e)
        {
            Debug.LogWarning("[AokanaSprite] failed to quarantine corrupted save '" + fn + "': " + e.Message);
        }
    }

    byte[] ReadFileImpl(string fn, long maxlen)
    {
        string full = FullSavePath(fn);
        if (!File.Exists(full)) return new byte[100];
        byte[] buf;
        using (var fs = new FileStream(full, FileMode.Open, FileAccess.Read, FileShare.Read))
        {
            long target = maxlen > 0 ? Math.Min(maxlen, fs.Length) : fs.Length;
            int n = checked((int)target);
            buf = new byte[n];
            int off = 0;
            while (off < n)
            {
                int r = fs.Read(buf, off, n - off);
                if (r <= 0) break;
                off += r;
            }
            if (off < n)
            {
                var trimmed = new byte[off];
                Buffer.BlockCopy(buf, 0, trimmed, 0, off);
                buf = trimmed;
            }
        }
        if (maxlen <= 0 && fn != null && fn.EndsWith(".dat", StringComparison.OrdinalIgnoreCase))
        {
            if (!IsValidSaveContainer(buf))
            {
                QuarantineCorruptFile(full, fn);
                return new byte[100];
            }
        }
        return buf;
    }

    bool WriteFileImpl(string fn, byte[] data)
    {
        if (string.IsNullOrEmpty(fn) || data == null) return false;
        if (shouldSkipWrite != null && shouldSkipWrite(fn))
        {
            Debug.Log("[AokanaSprite] preserved freshly imported save on quit: " + fn);
            return true;
        }
        EnsureSaveDir();
        string full = FullSavePath(fn);
        int rc = UnityMacNative.AtomicWriteFile(full, data, data.Length);
        if (rc != 1)
        {
            int errCode = rc < 0 ? -rc : 5;
            UnityMacNative.ReportSaveWriteError(fn, errCode);
            return false;
        }
        return true;
    }

    public override IMessage Invoke(IMessage msg)
    {
        var mc = msg as IMethodCallMessage;
        if (mc == null) return null;
        try
        {
            object[] args = mc.Args;
            object ret = null;
            switch (mc.MethodName)
            {
                case "ExistFile":
                    ret = File.Exists(FullSavePath(args != null && args.Length > 0 ? args[0] as string : ""));
                    break;
                case "ReadFile":
                    ret = ReadFileImpl(
                        args != null && args.Length > 0 ? args[0] as string : "",
                        args != null && args.Length > 1 && args[1] is long ? (long)args[1] : 0L);
                    break;
                case "WriteFile":
                    ret = WriteFileImpl(
                        args != null && args.Length > 0 ? args[0] as string : "",
                        args != null && args.Length > 1 ? args[1] as byte[] : null);
                    break;
                case "DeleteFile":
                {
                    string p = FullSavePath(args != null && args.Length > 0 ? args[0] as string : "");
                    if (File.Exists(p)) File.Delete(p);
                    break;
                }
                case "RenameFile":
                {
                    string s = FullSavePath(args != null && args.Length > 0 ? args[0] as string : "");
                    string d = FullSavePath(args != null && args.Length > 1 ? args[1] as string : "");
                    if (UnityMacNative.AtomicRenameFile(s, d) != 1 && File.Exists(s))
                    {
                        if (File.Exists(d)) File.Delete(d);
                        File.Move(s, d);
                    }
                    break;
                }
                case "GetType":
                    ret = GetProxiedType();
                    break;
                case "ToString":
                    ret = "AokanaSaveDataIoProxy(" + saveDir + ")";
                    break;
                case "GetHashCode":
                    ret = saveDir.GetHashCode();
                    break;
                case "Equals":
                    ret = ReferenceEquals(GetTransparentProxy(), args != null && args.Length > 0 ? args[0] : null);
                    break;
            }
            return new ReturnMessage(ret, null, 0, mc.LogicalCallContext, mc);
        }
        catch (Exception ex)
        {
            return new ReturnMessage(ex, mc);
        }
    }
}

public sealed class AokanaSpriteProfile : IUnityPortProfile
{
    const BindingFlags kAll = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance | BindingFlags.Static;

    UnityMacRuntime host;
    int lastProperFSW, lastProperFSH;
    int lastContinuousScroll;
    bool pendingAudioRecover;
    float recoverNotBefore;
    bool reflectionInit;
    bool warnedReflect;
    bool saveIoInstalled;
    bool bootGlobalNormalized;
    bool handlingSigterm;
    bool quittingSession;
    bool protectImportedSlot999;
    int lastAdvLineWhenImported = -1;
    bool wasInGallery;
    bool wasGalleryCharActive;
    int confirmKdownUnheldFrames;

    Type engineType;
    Type saveDataIoType;
    Type uiDefContainerType;
    Type videoType;
    FieldInfo fEngineStatic;
    FieldInfo fAllowQuit;
    FieldInfo fSaveData;
    FieldInfo fSaveDataIo;
    FieldInfo fProperFSW;
    FieldInfo fProperFSH;
    FieldInfo fSkipping;
    FieldInfo fSysPause;
    FieldInfo fAChannels;
    FieldInfo fUIFlow;
    FieldInfo fOps;
    FieldInfo fImgTrack;
    FieldInfo fActScr;
    FieldInfo fPrefs;
    FieldInfo fFontLoader;
    FieldInfo fImaging;
    FieldInfo fAdvMain;
    MethodInfo mReloadObjImage;
    FieldInfo fEngineLangStatic;
    PropertyInfo pSysPauseRunning;
    FieldInfo[] saChannelFields;
    FieldInfo fSaBgm;
    FieldInfo fSaMovie;
    FieldInfo fChSource;
    FieldInfo fChStream;
    PropertyInfo pChTargetActive;
    PropertyInfo pChFn;
    MethodInfo mLoadGlobalData;
    MethodInfo mSaveGlobalData;
    MethodInfo mLoadVBookmarkData;
    MethodInfo mSaveFile;
    PropertyInfo pUiMode;
    FieldInfo fUiQ;
    FieldInfo fUiTitleMenu;
    FieldInfo fUiTitleMenuEx;
    FieldInfo fUiSysConfirm;
    FieldInfo fUiGalleryCg;
    FieldInfo fUiGalleryReplay;
    FieldInfo fUiGalleryChar;
    FieldInfo fUiVBookmark;
    FieldInfo fUiSaveUi;
    FieldInfo fGalImgViewObj;
    FieldInfo fConfirmKdown;
    FieldInfo fConfirmCg;
    FieldInfo fTitleGalleryBtn;
    FieldInfo fTitleBgo0;
    FieldInfo fTitleBgo1;
    FieldInfo fTitleBtnGrpCg;
    FieldInfo fOpsFlags;
    MethodInfo mOpBgm;
    MethodInfo mFlagsGetVal;
    MethodInfo mFlagsSetVal;
    FieldInfo fImgTrackStat;
    FieldInfo fScrCurLine;
    FieldInfo fVideoInst;
    PropertyInfo pVideoActive;
    FieldInfo fVideoVplay;
    PropertyInfo pVpIsPlaying;

    readonly HashSet<object> activeChannelSnapshot = new HashSet<object>();

    public string Name { get { return "aokana_sprite"; } }

    public void Attach(UnityMacRuntime runtimeHost)
    {
        host = runtimeHost;
    }

    public void OnEnable() { }
    public void OnDisable() { }
    public void OnSceneLoaded(Scene scene, LoadSceneMode mode) { }

    public void OnAfterSceneLoad()
    {
        object eng = GetEngine();
        if (eng != null) InstallAtomicSaveIoIfNeeded(eng);
    }

    public bool OnWantsToQuit(bool isHandlingSigterm)
    {
        handlingSigterm = isHandlingSigterm;
        object eng = GetEngine();
        quittingSession = isHandlingSigterm || IsEngineAllowQuit(eng);
        return true;
    }

    public void OnGUI(bool isTextInputFocused, bool imeNow, bool imeRecent)
    {
        if (isTextInputFocused) return;
        Event e = Event.current;
        if (e == null) return;
        EventType et = e.type;
        if (et != EventType.KeyUp && et != EventType.KeyDown) return;

        KeyCode kc = e.keyCode;
        if (imeRecent)
        {
            if (IsImeGuardedKey(kc))
            {
                if (et == EventType.KeyUp && IsReturnKey(kc)) ReleaseConfirmKdownIfNeeded(GetEngine());
                e.Use();
                return;
            }
        }

        if (et == EventType.KeyUp)
        {
            bool hasMod = e.command || e.control || e.alt;
            if (hasMod && (kc == KeyCode.C || kc == KeyCode.E || kc == KeyCode.J || kc == KeyCode.T))
            {
                e.Use();
                return;
            }
            if (hasMod && IsReturnKey(kc))
            {
                ReleaseConfirmKdownIfNeeded(GetEngine());
                e.Use();
            }
        }
    }

    static bool IsReturnKey(KeyCode kc)
    {
        return kc == KeyCode.Return || kc == KeyCode.KeypadEnter || kc == (KeyCode)10;
    }

    static bool IsImeGuardedKey(KeyCode kc)
    {
        switch (kc)
        {
            case KeyCode.C:
            case KeyCode.E:
            case KeyCode.J:
            case KeyCode.T:
            case KeyCode.Escape:
            case KeyCode.Space:
            case KeyCode.Return:
            case KeyCode.KeypadEnter:
            case (KeyCode)10:
            case KeyCode.Backspace:
            case KeyCode.UpArrow:
            case KeyCode.DownArrow:
            case KeyCode.LeftArrow:
            case KeyCode.RightArrow:
            case KeyCode.PageUp:
            case KeyCode.PageDown:
                return true;
            default:
                return false;
        }
    }

    void EnsureReflection()
    {
        if (reflectionInit) return;
        reflectionInit = true;
        try
        {
            foreach (Assembly asm in AppDomain.CurrentDomain.GetAssemblies())
            {
                engineType = asm.GetType("EngineMain");
                if (engineType != null) break;
            }
            if (engineType == null) return;
            Assembly gameAsm = engineType.Assembly;

            fEngineStatic = engineType.GetField("engine", kAll);
            fAllowQuit = engineType.GetField("allowQuit", kAll);
            fSaveData = engineType.GetField("savedata", kAll);
            fProperFSW = engineType.GetField("properFSW", kAll);
            fProperFSH = engineType.GetField("properFSH", kAll);
            fSkipping = engineType.GetField("skipping", kAll);
            fSysPause = engineType.GetField("syspause", kAll);
            fAChannels = engineType.GetField("achannels", kAll);
            fUIFlow = engineType.GetField("uiflow", kAll);
            fOps = engineType.GetField("ops", kAll);
            fImgTrack = engineType.GetField("imgtrack", kAll);
            fActScr = engineType.GetField("actscr", kAll);
            fPrefs = engineType.GetField("prefs", kAll);
            fFontLoader = engineType.GetField("fontloader", kAll);
            fImaging = engineType.GetField("imaging", kAll);
            fAdvMain = engineType.GetField("advmain", kAll);
            mReloadObjImage = engineType.GetMethod("ReloadObjImage", kAll, null, new[] { typeof(bool) }, null);
            fEngineLangStatic = engineType.GetField("lang", BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Static);

            saveDataIoType = gameAsm.GetType("SaveDataIO");
            uiDefContainerType = gameAsm.GetType("UIDefContainer");
            videoType = gameAsm.GetType("Video");

            Type sdfType = gameAsm.GetType("SaveDataFile");
            if (sdfType != null)
            {
                fSaveDataIo = sdfType.GetField("io", kAll);
                mLoadGlobalData = sdfType.GetMethod("LoadGlobalData", kAll);
                mSaveGlobalData = sdfType.GetMethod("SaveGlobalData", kAll);
                mLoadVBookmarkData = sdfType.GetMethod("LoadVBookmarkData", kAll);
                mSaveFile = sdfType.GetMethod("SaveFile", kAll, null, new[] { typeof(int) }, null);
            }

            if (fSysPause != null)
                pSysPauseRunning = fSysPause.FieldType.GetProperty("isRunning", kAll);
            if (fAChannels != null)
            {
                saChannelFields = fAChannels.FieldType.GetFields(BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance);
                fSaBgm = fAChannels.FieldType.GetField("bgm", kAll);
                fSaMovie = fAChannels.FieldType.GetField("movie", kAll);
            }
            Type chType = gameAsm.GetType("AudioChannel");
            if (chType != null)
            {
                fChSource = chType.GetField("source", kAll);
                fChStream = chType.GetField("stream", kAll);
                pChTargetActive = chType.GetProperty("targetActive", kAll);
                pChFn = chType.GetProperty("fn", kAll);
            }

            Type uiflowType = gameAsm.GetType("UIFlow");
            if (uiflowType != null)
            {
                pUiMode = uiflowType.GetProperty("mode", kAll);
                fUiQ = uiflowType.GetField("uiQ", kAll);
                fUiTitleMenu = uiflowType.GetField("titleMenu", kAll);
                fUiTitleMenuEx = uiflowType.GetField("titleMenuEx", kAll);
                fUiSysConfirm = uiflowType.GetField("sysConfirm", kAll);
                fUiGalleryCg = uiflowType.GetField("galleryCg", kAll);
                fUiGalleryReplay = uiflowType.GetField("galleryReplay", kAll);
                fUiGalleryChar = uiflowType.GetField("galleryChar", kAll);
                fUiVBookmark = uiflowType.GetField("vbookmark", kAll);
                fUiSaveUi = uiflowType.GetField("saveui", kAll);
            }

            Type uiGalType = gameAsm.GetType("UIGallery");
            if (uiGalType != null) fGalImgViewObj = uiGalType.GetField("imgviewobj", kAll);

            Type uiConfType = gameAsm.GetType("UIConfirm");
            if (uiConfType != null)
            {
                fConfirmKdown = uiConfType.GetField("kdown", kAll);
                fConfirmCg = uiConfType.GetField("cg", kAll);
            }

            Type uiTitleType = gameAsm.GetType("UITitle");
            if (uiTitleType != null)
            {
                fTitleGalleryBtn = uiTitleType.GetField("gallerybtn", kAll);
                fTitleBgo0 = uiTitleType.GetField("bgo0", kAll);
                fTitleBgo1 = uiTitleType.GetField("bgo1", kAll);
                fTitleBtnGrpCg = uiTitleType.GetField("btngrpcg", kAll);
            }

            Type opsType = gameAsm.GetType("ScriptOps");
            if (opsType != null)
            {
                fOpsFlags = opsType.GetField("flags", kAll);
                mOpBgm = opsType.GetMethod("Op_bgm", kAll);
            }
            Type flagsType = gameAsm.GetType("ScriptFlags");
            if (flagsType != null)
            {
                mFlagsGetVal = flagsType.GetMethod("GetVal", kAll);
                mFlagsSetVal = flagsType.GetMethod("SetVal", kAll);
            }

            Type imgTrackType = gameAsm.GetType("ImgTracker");
            if (imgTrackType != null) fImgTrackStat = imgTrackType.GetField("stat", kAll);

            Type scrType = gameAsm.GetType("ScriptAokana");
            if (scrType != null) fScrCurLine = scrType.GetField("scrCurLine", kAll);

            if (videoType != null)
            {
                fVideoInst = videoType.GetField("_inst", kAll);
                pVideoActive = videoType.GetProperty("active", kAll);
                fVideoVplay = videoType.GetField("vplay", kAll);
                if (fVideoVplay != null)
                    pVpIsPlaying = fVideoVplay.FieldType.GetProperty("isPlaying", kAll);
            }
        }
        catch (Exception e)
        {
            if (!warnedReflect) { warnedReflect = true; Debug.LogWarning("[AokanaSprite] reflection init: " + e); }
        }
    }

    object GetEngine()
    {
        EnsureReflection();
        return fEngineStatic != null ? fEngineStatic.GetValue(null) : null;
    }

    bool IsEngineAllowQuit(object eng)
    {
        return eng != null && fAllowQuit != null && (bool)fAllowQuit.GetValue(eng);
    }

    bool IsSysRunning(object eng)
    {
        if (eng == null || fSysPause == null || pSysPauseRunning == null) return true;
        object sp = fSysPause.GetValue(eng);
        if (sp == null) return true;
        return (bool)pSysPauseRunning.GetValue(sp, null);
    }

    void InstallAtomicSaveIoIfNeeded(object eng)
    {
        if (saveIoInstalled || eng == null || fSaveData == null || fSaveDataIo == null || saveDataIoType == null) return;
        object sd = fSaveData.GetValue(eng);
        if (sd == null) return;
        try
        {
            string saveSub = Environment.GetEnvironmentVariable("UNITY_PORT_SAVE_SUBDIR");
            if (string.IsNullOrEmpty(saveSub)) saveSub = "SaveData";
            string slotPrefix = Environment.GetEnvironmentVariable("UNITY_PORT_CANONICAL_SLOT_PREFIX");
            if (string.IsNullOrEmpty(slotPrefix)) slotPrefix = "AoKanaExtra2_";
            string quickSaveSlot999 = slotPrefix + "999.dat";
            string saveDir = Path.GetFullPath(Application.dataPath + "/../" + saveSub);
            var proxy = new AokanaSaveDataIoProxy(
                saveDataIoType,
                saveDir,
                fn =>
                {
                    if (!protectImportedSlot999 || !string.Equals(fn, quickSaveSlot999, StringComparison.OrdinalIgnoreCase))
                        return false;
                    object curEng = GetEngine();
                    bool isQuitting = quittingSession || handlingSigterm || IsEngineAllowQuit(curEng);
                    if (isQuitting) return true;
                    protectImportedSlot999 = false;
                    return false;
                });
            fSaveDataIo.SetValue(sd, proxy.GetTransparentProxy());
            saveIoInstalled = true;
            Debug.Log("[AokanaSprite] atomic SaveDataIO installed (" + saveDir + ")");
        }
        catch (Exception e)
        {
            saveIoInstalled = true;
            Debug.LogWarning("[AokanaSprite] failed installing atomic SaveDataIO: " + e.Message);
        }
    }

    bool IsExtra1GalleryRule()
    {
        return fTitleBgo0 == null;
    }

    bool IsGalleryUnlockedByFlags(object flags)
    {
        if (IsExtra1GalleryRule())
        {
            int sum = 0;
            for (int idx = 1; idx <= 4; idx++)
            {
                sum += Convert.ToInt32(mFlagsGetVal.Invoke(flags, new object[] { idx, true }), CultureInfo.InvariantCulture);
            }
            return sum != 0;
        }
        return Convert.ToInt32(mFlagsGetVal.Invoke(flags, new object[] { 10, true }), CultureInfo.InvariantCulture) == 1;
    }

    static string GetTitleBgmName()
    {
        string bgm = Environment.GetEnvironmentVariable("UNITY_PORT_TITLE_BGM");
        return string.IsNullOrEmpty(bgm) ? "EX2_TLBGM" : bgm;
    }

    void NormalizeFullCgGalleryFlagIfNeeded(object eng)
    {
        if (eng == null || fImgTrack == null || fImgTrackStat == null || fOps == null ||
            fOpsFlags == null || mFlagsGetVal == null || mFlagsSetVal == null) return;
        try
        {
            object it = fImgTrack.GetValue(eng);
            var stat = it != null ? fImgTrackStat.GetValue(it) as IDictionary : null;
            if (stat == null || stat.Count < 150) return;

            int unlocked = 0;
            foreach (DictionaryEntry de in stat)
            {
                if (de.Value is bool && (bool)de.Value) unlocked++;
            }
            if (unlocked < 150) return;

            object ops = fOps.GetValue(eng);
            object flags = ops != null ? fOpsFlags.GetValue(ops) : null;
            if (flags == null) return;

            if (!IsGalleryUnlockedByFlags(flags))
            {
                int targetFlag = IsExtra1GalleryRule() ? 1 : 10;
                ParameterInfo[] ps = mFlagsSetVal.GetParameters();
                object valArg = (ps.Length >= 3 && ps[2].ParameterType == typeof(byte)) ? (object)(byte)1 : (object)1;
                mFlagsSetVal.Invoke(flags, new object[] { targetFlag, true, valArg });
                Debug.Log("[AokanaSprite] enabled global flag[" + targetFlag + "]=1 for Full-CG system.dat (" + unlocked + " unlocked entries)");
                RefreshTitleGalleryState(eng);
            }
        }
        catch (Exception e)
        {
            Debug.LogWarning("[AokanaSprite] full-CG gallery flag check: " + e.Message);
        }
    }

    void RefreshTitleGalleryState(object eng)
    {
        if (eng == null || fUIFlow == null || fUiTitleMenu == null || fOps == null || fOpsFlags == null || mFlagsGetVal == null) return;
        try
        {
            object uiflow = fUIFlow.GetValue(eng);
            var titleGo = uiflow != null ? fUiTitleMenu.GetValue(uiflow) as GameObject : null;
            if (titleGo == null) return;
            Component uiTitle = FindComponentInTree(titleGo, "UITitle");
            if (uiTitle == null) return;

            object ops = fOps.GetValue(eng);
            object flags = ops != null ? fOpsFlags.GetValue(ops) : null;
            if (flags == null) return;
            bool unlocked = IsGalleryUnlockedByFlags(flags);

            if (fTitleGalleryBtn != null)
            {
                var galBtn = fTitleGalleryBtn.GetValue(uiTitle) as UnityEngine.UI.Selectable;
                if (galBtn != null) galBtn.interactable = unlocked;
            }
            if (fTitleBgo0 != null && fTitleBgo1 != null)
            {
                var b0 = fTitleBgo0.GetValue(uiTitle) as GameObject;
                var b1 = fTitleBgo1.GetValue(uiTitle) as GameObject;
                if (b0 != null && b1 != null && titleGo.activeInHierarchy)
                {
                    b0.SetActive(!unlocked);
                    b1.SetActive(unlocked);
                }
            }
        }
        catch { }
    }

    int GetCurScrLine(object eng)
    {
        if (eng == null || fActScr == null || fScrCurLine == null) return -1;
        object scr = fActScr.GetValue(eng);
        return scr != null ? (int)fScrCurLine.GetValue(scr) : -1;
    }

    static Component FindComponentInTree(GameObject root, string typeName)
    {
        if (root == null) return null;
        Component direct = root.GetComponent(typeName);
        if (direct != null) return direct;
        foreach (MonoBehaviour mb in root.GetComponentsInChildren<MonoBehaviour>(true))
        {
            if (mb != null && mb.GetType().Name == typeName)
                return mb;
        }
        return null;
    }

    public void OnPendingSaveImports(int flags, bool isQuittingOrSigterm)
    {
        if (flags == 0) return;
        object eng = GetEngine();
        if (eng == null || fSaveData == null) return;
        object sd = fSaveData.GetValue(eng);
        if (sd == null) return;

        bool refreshOpenUi = !isQuittingOrSigterm && !quittingSession && !handlingSigterm && !IsEngineAllowQuit(eng);
        object uiflow = fUIFlow != null ? fUIFlow.GetValue(eng) : null;
        bool langChanged = false;

        try
        {
            if ((flags & 1) != 0 && mLoadGlobalData != null)
            {
                int prevLang = fEngineLangStatic != null ? Convert.ToInt32(fEngineLangStatic.GetValue(null), CultureInfo.InvariantCulture) : -1;
                mLoadGlobalData.Invoke(sd, null);
                NormalizeFullCgGalleryFlagIfNeeded(eng);
                RefreshTitleGalleryState(eng);

                if (fPrefs != null && fEngineLangStatic != null)
                {
                    object prefs = fPrefs.GetValue(eng);
                    FieldInfo fSysLang = prefs != null ? prefs.GetType().GetField("sysLang", kAll) : null;
                    object optLang = fSysLang != null ? fSysLang.GetValue(prefs) : null;
                    FieldInfo fOptVal = optLang != null ? optLang.GetType().GetField("value", kAll) : null;
                    if (fOptVal != null)
                    {
                        int newLang = Convert.ToInt32(fOptVal.GetValue(optLang), CultureInfo.InvariantCulture);
                        if (newLang != prevLang)
                        {
                            langChanged = true;
                            fEngineLangStatic.SetValue(null, newLang);
                            if (uiDefContainerType != null)
                            {
                                MethodInfo mReload = uiDefContainerType.GetMethod("ReloadAll", kAll);
                                if (mReload != null) mReload.Invoke(null, null);
                            }
                            if (fFontLoader != null)
                            {
                                object fl = fFontLoader.GetValue(eng);
                                MethodInfo mApplyFont = fl != null ? fl.GetType().GetMethod("ApplyAll", kAll) : null;
                                if (mApplyFont != null) mApplyFont.Invoke(fl, null);
                            }
                            else
                            {
                                // EXTRA1 language refresh mirrors EngineMain::SetLang (ImgCacheResetLang + UIAdv::ReinitUI + ReloadObjImage)
                                if (fImaging != null)
                                {
                                    object img = fImaging.GetValue(eng);
                                    MethodInfo mResetLang = img != null ? img.GetType().GetMethod("ImgCacheResetLang", kAll, null, Type.EmptyTypes, null) : null;
                                    if (mResetLang != null) mResetLang.Invoke(img, null);
                                }
                                if (fAdvMain != null)
                                {
                                    object adv = fAdvMain.GetValue(eng);
                                    MethodInfo mReinit = adv != null ? adv.GetType().GetMethod("ReinitUI", kAll, null, Type.EmptyTypes, null) : null;
                                    if (mReinit != null) mReinit.Invoke(adv, null);
                                }
                                if (mReloadObjImage != null)
                                {
                                    mReloadObjImage.Invoke(eng, new object[] { true });
                                }
                            }
                        }
                    }
                }

                if (refreshOpenUi && uiflow != null && fUiGalleryCg != null)
                {
                    var galCgGo = fUiGalleryCg.GetValue(uiflow) as GameObject;
                    Component uiGal = FindComponentInTree(galCgGo, "UIGallery");
                    if (uiGal != null && galCgGo != null && galCgGo.activeInHierarchy)
                    {
                        FieldInfo fInitDone = uiGal.GetType().GetField("initdone", kAll);
                        bool initDone = fInitDone == null || (fInitDone.GetValue(uiGal) is bool && (bool)fInitDone.GetValue(uiGal));
                        if (initDone)
                        {
                            MethodInfo mGalRefresh = uiGal.GetType().GetMethod("RefreshUI", kAll, null, new[] { typeof(bool) }, null);
                            if (mGalRefresh != null) mGalRefresh.Invoke(uiGal, new object[] { true });
                        }
                    }
                }
                Debug.Log("[AokanaSprite] hot-reloaded imported system.dat into live engine state");
            }

            if (((flags & 2) != 0 || langChanged) && mLoadVBookmarkData != null && uiflow != null && fUiVBookmark != null)
            {
                var vbmGo = fUiVBookmark.GetValue(uiflow) as GameObject;
                Component uiVbm = FindComponentInTree(vbmGo, "UIVBookmark");
                FieldInfo fBmArr = uiVbm != null ? uiVbm.GetType().GetField("bookmarks", kAll) : null;
                if (uiVbm != null && fBmArr != null && fBmArr.GetValue(uiVbm) != null)
                {
                    if ((flags & 2) != 0)
                    {
                        mLoadVBookmarkData.Invoke(sd, null);
                        Debug.Log("[AokanaSprite] hot-reloaded imported vbookmark.dat");
                    }
                    if (refreshOpenUi && vbmGo != null && vbmGo.activeInHierarchy)
                    {
                        MethodInfo mVbmRefresh = uiVbm.GetType().GetMethod("RefreshUI", kAll, null, Type.EmptyTypes, null);
                        if (mVbmRefresh != null) mVbmRefresh.Invoke(uiVbm, null);
                    }
                }
            }

            if ((flags & 4) != 0)
            {
                protectImportedSlot999 = true;
                lastAdvLineWhenImported = GetCurScrLine(eng);
            }

            if (refreshOpenUi && ((flags & 8) != 0 || (flags & 4) != 0 || langChanged) && uiflow != null && fUiSaveUi != null)
            {
                var saveuiGo = fUiSaveUi.GetValue(uiflow) as GameObject;
                Component uiLoadSave = FindComponentInTree(saveuiGo, "UILoadSave");
                FieldInfo fItems = uiLoadSave != null ? uiLoadSave.GetType().GetField("items", kAll) : null;
                if (uiLoadSave != null && fItems != null && fItems.GetValue(uiLoadSave) != null)
                {
                    MethodInfo mFindLatest = uiLoadSave.GetType().GetMethod("FindLatestFile", kAll, null, Type.EmptyTypes, null);
                    FieldInfo fLatestIdx = uiLoadSave.GetType().GetField("latestIdx", kAll);
                    if (mFindLatest != null && fLatestIdx != null)
                    {
                        fLatestIdx.SetValue(uiLoadSave, mFindLatest.Invoke(uiLoadSave, null));
                    }
                    if (saveuiGo != null && saveuiGo.activeInHierarchy)
                    {
                        MethodInfo mSaveRefresh = uiLoadSave.GetType().GetMethod("RefreshUI", kAll, null, new[] { typeof(bool) }, null);
                        if (mSaveRefresh != null)
                        {
                            mSaveRefresh.Invoke(uiLoadSave, new object[] { true });
                            Debug.Log("[AokanaSprite] refreshed open Save/Load UI for imported slots");
                        }
                    }
                }
            }
        }
        catch (Exception e)
        {
            Debug.LogWarning("[AokanaSprite] hot-reload imported saves: " + e.Message);
        }
    }

    public bool OnSigtermFlush()
    {
        handlingSigterm = true;
        quittingSession = true;
        object eng = GetEngine();
        if (eng != null)
        {
            InstallAtomicSaveIoIfNeeded(eng);
            if (fAllowQuit != null) fAllowQuit.SetValue(eng, true);
            object sd = fSaveData != null ? fSaveData.GetValue(eng) : null;
            if (sd != null && mSaveGlobalData != null)
            {
                mSaveGlobalData.Invoke(sd, null);
            }
            if (sd != null && mSaveFile != null && fUIFlow != null && pUiMode != null && !protectImportedSlot999)
            {
                object uiflow = fUIFlow.GetValue(eng);
                int mode = uiflow != null ? Convert.ToInt32(pUiMode.GetValue(uiflow, null), CultureInfo.InvariantCulture) : 0;
                if (mode == 2)
                {
                    mSaveFile.Invoke(sd, new object[] { 999 });
                }
            }
        }
        return true;
    }

    GameObject PeekUiTop(object uiflow)
    {
        if (uiflow == null || fUiQ == null) return null;
        object q = fUiQ.GetValue(uiflow);
        if (q == null) return null;
        PropertyInfo pCount = q.GetType().GetProperty("Count", kAll);
        if (pCount != null && (int)pCount.GetValue(q, null) <= 0) return null;
        MethodInfo mPeek = q.GetType().GetMethod("Peek", kAll);
        return mPeek != null ? mPeek.Invoke(q, null) as GameObject : null;
    }

    void UpdateGalleryAndInputHooks(object eng)
    {
        if (eng == null || fUIFlow == null) return;
        object uiflow = fUIFlow.GetValue(eng);
        if (uiflow == null) return;

        var galCgGo = fUiGalleryCg != null ? fUiGalleryCg.GetValue(uiflow) as GameObject : null;
        var galReplayGo = fUiGalleryReplay != null ? fUiGalleryReplay.GetValue(uiflow) as GameObject : null;
        var galCharGo = fUiGalleryChar != null ? fUiGalleryChar.GetValue(uiflow) as GameObject : null;

        bool cgActive = galCgGo != null && galCgGo.activeInHierarchy;
        bool replayActive = galReplayGo != null && galReplayGo.activeInHierarchy;
        bool charActive = galCharGo != null && galCharGo.activeInHierarchy;

        if (charActive && !wasGalleryCharActive && host != null)
        {
            host.SweepTmpInputFields();
        }
        wasGalleryCharActive = charActive;

        int wantContinuous = 0;
        if (cgActive && fGalImgViewObj != null)
        {
            Component uiGal = FindComponentInTree(galCgGo, "UIGallery");
            var imgViewObj = uiGal != null ? fGalImgViewObj.GetValue(uiGal) as GameObject : null;
            if (imgViewObj != null && imgViewObj.activeInHierarchy)
            {
                wantContinuous = 1;
            }
        }
        if (wantContinuous != lastContinuousScroll)
        {
            lastContinuousScroll = wantContinuous;
            UnityMacNative.SetContinuousScrollMode(wantContinuous);
        }

        bool inGalleryNow = cgActive || replayActive || charActive;
        if (wasInGallery && !inGalleryNow && pUiMode != null && fOps != null && mOpBgm != null && fAChannels != null && fSaBgm != null)
        {
            int mode = Convert.ToInt32(pUiMode.GetValue(uiflow, null), CultureInfo.InvariantCulture);
            GameObject top = PeekUiTop(uiflow);
            var titleGo = fUiTitleMenu != null ? fUiTitleMenu.GetValue(uiflow) as GameObject : null;
            var titleExGo = fUiTitleMenuEx != null ? fUiTitleMenuEx.GetValue(uiflow) as GameObject : null;
            if (mode == 1 && (top == titleGo || top == titleExGo))
            {
                bool titleTransitioning = false;
                if (titleGo != null && fTitleBtnGrpCg != null)
                {
                    Component uiTitle = FindComponentInTree(titleGo, "UITitle");
                    var cg = uiTitle != null ? fTitleBtnGrpCg.GetValue(uiTitle) as CanvasGroup : null;
                    if (cg != null && !cg.interactable) titleTransitioning = true;
                }
                if (!titleTransitioning)
                {
                    object sac = fAChannels.GetValue(eng);
                    object bgmCh = sac != null ? fSaBgm.GetValue(sac) : null;
                    if (bgmCh != null)
                    {
                        string fn = pChFn != null ? (pChFn.GetValue(bgmCh, null) as string) : null;
                        bool targetActive = pChTargetActive != null && (bool)pChTargetActive.GetValue(bgmCh, null);
                        var src = fChSource != null ? fChSource.GetValue(bgmCh) as AudioSource : null;
                        string titleBgm = GetTitleBgmName();
                        if (fn != titleBgm || !targetActive || src == null || !src.isPlaying)
                        {
                            object ops = fOps.GetValue(eng);
                            if (ops != null) mOpBgm.Invoke(ops, new object[] { titleBgm, 0, -1f, 1f });
                        }
                    }
                }
            }
        }
        wasInGallery = inGalleryNow;
    }

    void ReleaseConfirmKdownIfNeeded(object eng)
    {
        if (eng == null || fUIFlow == null || fUiSysConfirm == null || fConfirmKdown == null || fConfirmCg == null) return;
        object uiflow = fUIFlow.GetValue(eng);
        var confGo = uiflow != null ? fUiSysConfirm.GetValue(uiflow) as GameObject : null;
        if (confGo == null || !confGo.activeInHierarchy) return;
        Component uiConfirm = FindComponentInTree(confGo, "UIConfirm");
        if (uiConfirm == null) return;
        if ((bool)fConfirmKdown.GetValue(uiConfirm))
        {
            fConfirmKdown.SetValue(uiConfirm, false);
            var cg = fConfirmCg.GetValue(uiConfirm) as CanvasGroup;
            if (cg != null) cg.interactable = true;
            confirmKdownUnheldFrames = 0;
        }
    }

    void MonitorConfirmKdownState(object eng)
    {
        if (eng == null || fUIFlow == null || fUiSysConfirm == null || fConfirmKdown == null || fConfirmCg == null) return;
        object uiflow = fUIFlow.GetValue(eng);
        var confGo = uiflow != null ? fUiSysConfirm.GetValue(uiflow) as GameObject : null;
        if (confGo == null || !confGo.activeInHierarchy)
        {
            confirmKdownUnheldFrames = 0;
            return;
        }
        Component uiConfirm = FindComponentInTree(confGo, "UIConfirm");
        if (uiConfirm == null || !(bool)fConfirmKdown.GetValue(uiConfirm))
        {
            confirmKdownUnheldFrames = 0;
            return;
        }
        bool retHeld = Input.GetKey(KeyCode.Return) || Input.GetKey(KeyCode.KeypadEnter) || Input.GetKey((KeyCode)10);
        if (retHeld)
        {
            confirmKdownUnheldFrames = 0;
        }
        else if (++confirmKdownUnheldFrames >= 2)
        {
            ReleaseConfirmKdownIfNeeded(eng);
        }
    }

    void SnapshotPlayingChannels(object eng)
    {
        if (eng == null || fAChannels == null || saChannelFields == null || fChSource == null || fChStream == null) return;
        object sac = fAChannels.GetValue(eng);
        if (sac == null) return;
        for (int i = 0; i < saChannelFields.Length; i++)
        {
            object ch = saChannelFields[i].GetValue(sac);
            if (ch == null) continue;
            var src = fChSource.GetValue(ch) as AudioSource;
            object stream = fChStream.GetValue(ch);
            bool targetActive = pChTargetActive != null && (bool)pChTargetActive.GetValue(ch, null);
            if (src != null && stream != null && targetActive && src.isPlaying)
                activeChannelSnapshot.Add(ch);
            else
                activeChannelSnapshot.Remove(ch);
        }
    }

    public void OnAudioConfigurationChanged(bool deviceWasChanged)
    {
        object eng = GetEngine();
        if (eng != null && IsSysRunning(eng))
        {
            RecoverStreamingAudio(eng, forceAllTargetActive: deviceWasChanged);
        }
        else
        {
            pendingAudioRecover = true;
            recoverNotBefore = Time.unscaledTime + 0.1f;
        }
    }

    static int ReadStreamIntMember(Type st, object stream, string name)
    {
        FieldInfo fi = st.GetField(name, kAll);
        if (fi != null) return Convert.ToInt32(fi.GetValue(stream), CultureInfo.InvariantCulture);
        PropertyInfo pi = st.GetProperty(name, kAll);
        if (pi != null) return Convert.ToInt32(pi.GetValue(stream, null), CultureInfo.InvariantCulture);
        return 0;
    }

    void RecoverStreamingAudio(object eng, bool forceAllTargetActive)
    {
        if (eng == null || fAChannels == null || saChannelFields == null || fChSource == null || fChStream == null) return;
        object sac = fAChannels.GetValue(eng);
        if (sac == null) return;

        int recovered = 0;
        for (int i = 0; i < saChannelFields.Length; i++)
        {
            object ch = saChannelFields[i].GetValue(sac);
            if (ch == null) continue;
            var src = fChSource.GetValue(ch) as AudioSource;
            object stream = fChStream.GetValue(ch);
            if (src == null || stream == null) continue;

            bool targetActive = pChTargetActive != null && (bool)pChTargetActive.GetValue(ch, null);
            if (!targetActive)
            {
                activeChannelSnapshot.Remove(ch);
                continue;
            }
            bool wasPlaying = activeChannelSnapshot.Contains(ch);
            if (!forceAllTargetActive)
            {
                if (!wasPlaying || src.isPlaying) continue;
            }
            else
            {
                if (!wasPlaying && !src.isPlaying && !src.loop) continue;
            }

            try
            {
                Type st = stream.GetType();
                FieldInfo fDisposed = st.GetField("disposed", kAll);
                if (fDisposed != null && (bool)fDisposed.GetValue(stream)) continue;

                PropertyInfo pPos = st.GetProperty("pos", kAll);
                int pos = pPos != null ? (int)pPos.GetValue(stream, null) : 0;
                int samples = ReadStreamIntMember(st, stream, "samples");
                int channels = ReadStreamIntMember(st, stream, "channels");
                int freq = ReadStreamIntMember(st, stream, "freq");

                if (!src.loop && samples > 0 && pos >= samples) continue;
                if (pos < 0) pos = 0;
                if (samples > 0 && pos >= samples) pos = pos % samples;

                bool loop = src.loop;
                float vol = src.volume;
                float pan = src.panStereo;
                AudioClip oldClip = src.clip;
                try
                {
                src.Stop();
                src.clip = null;

                AudioClip newClip = null;
                FieldInfo fUnderPos = st.GetField("_pos", kAll);
                FieldInfo fCurSample = st.GetField("cursample", kAll);
                FieldInfo fReady = st.GetField("ready", kAll);

                if (!loop && pos > 0 && samples > pos && channels > 0 && freq > 0)
                {
                    if (pPos != null && pPos.CanWrite) pPos.SetValue(stream, pos, null);
                    if (fUnderPos != null) fUnderPos.SetValue(stream, pos);
                    if (fCurSample != null) fCurSample.SetValue(stream, (long)pos * channels);
                    if (fReady != null) fReady.SetValue(stream, true);
                    var pcmCb = Delegate.CreateDelegate(typeof(AudioClip.PCMReaderCallback), stream, "Read", false, false)
                                as AudioClip.PCMReaderCallback;
                    if (pcmCb != null)
                    {
                        newClip = AudioClip.Create(string.Empty, samples - pos, channels, freq, true, pcmCb);
                    }
                }

                if (newClip == null)
                {
                    // EXTRA2 provides 1-arg GetAudioClip(int startPos); EXTRA1 provides 0-arg GetAudioClip().
                    MethodInfo mGetClip1 = st.GetMethod("GetAudioClip", kAll, null, new[] { typeof(int) }, null);
                    if (mGetClip1 != null)
                    {
                        newClip = mGetClip1.Invoke(stream, new object[] { pos }) as AudioClip;
                        if (fUnderPos != null) fUnderPos.SetValue(stream, pos);
                        if (fCurSample != null && channels > 0) fCurSample.SetValue(stream, (long)pos * channels);
                    }
                    else
                    {
                        // For EXTRA1 with pos > 0, seek & mark ready BEFORE AudioClip.Create so FMOD pre-fills from pos (no rewind echo).
                        if (pos > 0 && samples > 0 && channels > 0 && freq > 0)
                        {
                            if (pPos != null && pPos.CanWrite) pPos.SetValue(stream, pos, null);
                            if (fUnderPos != null) fUnderPos.SetValue(stream, pos);
                            if (fCurSample != null && channels > 0) fCurSample.SetValue(stream, (long)pos * channels);
                            if (fReady != null) fReady.SetValue(stream, true);
                            var pcmCb = Delegate.CreateDelegate(typeof(AudioClip.PCMReaderCallback), stream, "Read", false, false)
                                        as AudioClip.PCMReaderCallback;
                            if (pcmCb != null)
                            {
                                newClip = AudioClip.Create(string.Empty, samples, channels, freq, true, pcmCb);
                            }
                        }
                        if (newClip == null)
                        {
                            MethodInfo mGetClip0 = st.GetMethod("GetAudioClip", kAll, null, Type.EmptyTypes, null);
                            if (mGetClip0 != null)
                            {
                                newClip = mGetClip0.Invoke(stream, null) as AudioClip;
                            }
                        }
                    }
                }

                if (newClip == null)
                {
                    // Preserve original clip if recovery failed so we never permanently mute an active channel.
                    src.clip = oldClip;
                    continue;
                }
                src.clip = newClip;
                src.loop = loop;
                src.volume = vol;
                src.panStereo = pan;
                src.Play();
                if (oldClip != null && oldClip != newClip) UnityEngine.Object.Destroy(oldClip);
                activeChannelSnapshot.Add(ch);
                recovered++;
                }
                catch
                {
                    if (src.clip == null && oldClip != null) src.clip = oldClip;
                    throw;
                }
            }
            catch (Exception e)
            {
                Debug.LogWarning("[AokanaSprite] audio stream recovery failed: " + e.Message);
            }
        }

        if (forceAllTargetActive && fSaMovie != null && fVideoInst != null && pVideoActive != null && fVideoVplay != null && pVpIsPlaying != null)
        {
            try
            {
                object vid = fVideoInst.GetValue(null);
                if (vid != null && (bool)pVideoActive.GetValue(vid, null))
                {
                    object vp = fVideoVplay.GetValue(vid);
                    if (vp != null && (bool)pVpIsPlaying.GetValue(vp, null))
                    {
                        object movieCh = fSaMovie.GetValue(sac);
                        var movieSrc = movieCh != null ? fChSource.GetValue(movieCh) as AudioSource : null;
                        if (movieSrc != null && !movieSrc.isPlaying)
                        {
                            movieSrc.Play();
                            recovered++;
                        }
                    }
                }
            }
            catch (Exception e)
            {
                Debug.LogWarning("[AokanaSprite] movie audio recovery failed: " + e.Message);
            }
        }

        if (recovered > 0)
            Debug.Log("[AokanaSprite] recovered " + recovered + " streaming audio channel(s)");
    }

    public void OnDisplayMetricsChanged(Resolution cur)
    {
        object eng = GetEngine();
        if (eng != null && fProperFSW != null && fProperFSH != null && cur.width > 0 && cur.height > 0)
        {
            fProperFSW.SetValue(eng, cur.width);
            fProperFSH.SetValue(eng, cur.height);
            if (cur.width != lastProperFSW || cur.height != lastProperFSH)
            {
                lastProperFSW = cur.width;
                lastProperFSH = cur.height;
                Debug.Log("[AokanaSprite] refreshed display metrics: properFS=" + cur.width + "x" + cur.height);
            }
        }
    }

    public void OnPreUpdate(bool isHandlingSigterm)
    {
        handlingSigterm = isHandlingSigterm;
        object eng = GetEngine();
        if (!handlingSigterm) quittingSession = IsEngineAllowQuit(eng);
        if (eng != null)
        {
            InstallAtomicSaveIoIfNeeded(eng);
            if (!bootGlobalNormalized)
            {
                bootGlobalNormalized = true;
                NormalizeFullCgGalleryFlagIfNeeded(eng);
            }
            if (protectImportedSlot999 && GetCurScrLine(eng) != lastAdvLineWhenImported)
            {
                protectImportedSlot999 = false;
            }
        }
    }

    public void OnActiveUpdate()
    {
        object eng = GetEngine();
        UpdateGalleryAndInputHooks(eng);
        MonitorConfirmKdownState(eng);

        if (pendingAudioRecover && Time.unscaledTime >= recoverNotBefore)
        {
            if (eng != null && IsSysRunning(eng))
            {
                pendingAudioRecover = false;
                RecoverStreamingAudio(eng, forceAllTargetActive: true);
            }
        }
        else if (!pendingAudioRecover && eng != null && IsSysRunning(eng))
        {
            SnapshotPlayingChannels(eng);
        }
    }

    public void OnFocusChanged(bool appActive)
    {
        object eng = GetEngine();
        if (!appActive)
        {
            if (eng != null && fSkipping != null) fSkipping.SetValue(eng, false);
            ReleaseConfirmKdownIfNeeded(eng);
            if (eng != null && IsSysRunning(eng)) SnapshotPlayingChannels(eng);
        }
        else
        {
            ReleaseConfirmKdownIfNeeded(eng);
            if (eng != null && IsSysRunning(eng))
                RecoverStreamingAudio(eng, forceAllTargetActive: false);
        }
    }

    public void OnSystemWake()
    {
        pendingAudioRecover = true;
        recoverNotBefore = Time.unscaledTime + 0.25f;
    }
}
