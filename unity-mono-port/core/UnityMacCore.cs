// Generic managed bootstrap & runtime assembly for Unity (Mono) macOS ports (UnityPortRuntime.dll).
// Registered via RuntimeInitializeOnLoads.json without modifying game assemblies.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using UnityEngine;
using UnityEngine.SceneManagement;

public interface IUnityPortProfile
{
    string Name { get; }
    void Attach(UnityMacRuntime host);
    void OnEnable();
    void OnDisable();
    void OnAfterSceneLoad();
    void OnSceneLoaded(Scene scene, LoadSceneMode mode);
    void OnGUI(bool isTextInputFocused, bool imeNow, bool imeRecent);
    void OnPreUpdate(bool isHandlingSigterm);
    void OnActiveUpdate();
    void OnDisplayMetricsChanged(Resolution currentResolution);
    void OnFocusChanged(bool appActive);
    void OnSystemWake();
    void OnAudioConfigurationChanged(bool deviceWasChanged);
    void OnPendingSaveImports(int importedFlags, bool isQuittingOrSigterm);
    bool OnWantsToQuit(bool isHandlingSigterm);
    bool OnSigtermFlush();
}

public static class UnityMacNative
{
    [DllImport("unitymac", EntryPoint = "umac_init")]
    public static extern int Init();

    [DllImport("unitymac", EntryPoint = "umac_poll_display_change")]
    public static extern int PollDisplayChange();

    [DllImport("unitymac", EntryPoint = "umac_poll_interrupt_state")]
    public static extern void PollInterruptState(out int wake, out int focusGen, out int appActive);

    [DllImport("unitymac", EntryPoint = "umac_clamp_window")]
    public static extern void ClampWindow(int center);

    [DllImport("unitymac", EntryPoint = "umac_has_ime_marked_text")]
    public static extern int HasImeMarkedText();

    [DllImport("unitymac", EntryPoint = "umac_set_text_input_focused")]
    public static extern void SetTextInputFocused(int focused);

    [DllImport("unitymac", EntryPoint = "umac_set_continuous_scroll_mode")]
    public static extern void SetContinuousScrollMode(int enabled);

    [DllImport("unitymac", EntryPoint = "umac_consume_text_edit_action")]
    public static extern int ConsumeTextEditAction();

    [DllImport("unitymac", EntryPoint = "umac_consume_imported_saves")]
    public static extern int ConsumeImportedSaves();

    [DllImport("unitymac", EntryPoint = "umac_poll_sigterm")]
    public static extern int PollSigterm();

    [DllImport("unitymac", EntryPoint = "umac_complete_sigterm_flush")]
    public static extern void CompleteSigtermFlush();

    [DllImport("unitymac", EntryPoint = "umac_atomic_write_file")]
    public static extern int AtomicWriteFile(string path, byte[] data, int len);

    [DllImport("unitymac", EntryPoint = "umac_atomic_rename_file")]
    public static extern int AtomicRenameFile(string srcPath, string dstPath);

    [DllImport("unitymac", EntryPoint = "umac_report_save_write_error")]
    public static extern void ReportSaveWriteError(string fileName, int errCode);
}

public static class UnityMacBootstrap
{
    static GameObject runtimeObj;
    static UnityMacShaderFixer shaderFixer;
    static UnityMacRuntime macRuntime;
    static bool checkedSilentMode;
    static bool forceSilentAudio;

    // loadTypes 4 (SubsystemRegistration): runs before any scene object's Awake reads Application.dataPath.
    // Init itself must NEVER reference Application.dataPath directly so Mono does not cache Unity's original icall.
    public static void Init()
    {
        ConfigureInvariantCulture();
        int r = UnityMacNative.Init();
        EnforceSilentAudioIfNeeded();
        Report(r);
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    static void ConfigureInvariantCulture()
    {
        CultureInfo.DefaultThreadCurrentCulture = CultureInfo.InvariantCulture;
        CultureInfo.DefaultThreadCurrentUICulture = CultureInfo.InvariantCulture;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    internal static void EnforceSilentAudioIfNeeded()
    {
        if (!checkedSilentMode)
        {
            checkedSilentMode = true;
            forceSilentAudio = Application.isBatchMode;
            if (!forceSilentAudio)
            {
                string muteEnv = Environment.GetEnvironmentVariable("UNITY_PORT_MUTE");
                string qaEnv = Environment.GetEnvironmentVariable("UNITY_PORT_QA_MODE");
                if (muteEnv == "1" || string.Equals(muteEnv, "true", StringComparison.OrdinalIgnoreCase) || qaEnv == "1")
                {
                    forceSilentAudio = true;
                }
                else
                {
                    string[] args = Environment.GetCommandLineArgs();
                    for (int i = 0; i < args.Length; i++)
                    {
                        if (args[i] == "-batchmode" || args[i] == "-mute")
                        {
                            forceSilentAudio = true;
                            break;
                        }
                    }
                }
            }
        }
        if (forceSilentAudio && AudioListener.volume != 0f)
        {
            AudioListener.volume = 0f;
        }
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    static void Report(int r)
    {
        Debug.Log("[UnityMac] dataPath redirect: " + (r == 1 ? Application.dataPath : "not installed (" + r + ")"));
    }

    // loadTypes 1 (BeforeSceneLoad)
    public static void BeforeSceneLoad()
    {
        ConfigureInvariantCulture();
        EnforceSilentAudioIfNeeded();
        EnsureRuntime("BeforeSceneLoad");
    }

    // loadTypes 0 (AfterSceneLoad)
    public static void Start()
    {
        EnsureRuntime("AfterSceneLoad");
        EnforceSilentAudioIfNeeded();
        if (macRuntime != null) macRuntime.OnAfterSceneLoad();
        if (shaderFixer != null) shaderFixer.SweepNow("AfterSceneLoad");
    }

    static void EnsureRuntime(string stage)
    {
        if (runtimeObj != null) return;
        runtimeObj = new GameObject("UnityPortRuntime");
        UnityEngine.Object.DontDestroyOnLoad(runtimeObj);
        shaderFixer = runtimeObj.AddComponent<UnityMacShaderFixer>();
        macRuntime = runtimeObj.AddComponent<UnityMacRuntime>();
        string profName = macRuntime.ProfileName;
        Debug.Log("[UnityMac] runtime started (" + stage + ", profile=" + profName + ")");
    }
}

// Re-points any non-canonical AssetBundle Shader instances on Materials to Shader.Find(name)
// on sceneLoaded, on TMP_Text rebuild, and on a lightweight periodic sweep.
public class UnityMacShaderFixer : MonoBehaviour
{
    float next;
#if HAS_TMP
    bool warned;
#endif
    readonly Dictionary<Shader, Shader> canonical = new Dictionary<Shader, Shader>();

    void OnEnable()
    {
#if HAS_TMP
        TMPro.TMPro_EventManager.TEXT_CHANGED_EVENT.Add(OnTextChanged);
#endif
        SceneManager.sceneLoaded += OnSceneLoaded;
    }

    void OnDisable()
    {
#if HAS_TMP
        TMPro.TMPro_EventManager.TEXT_CHANGED_EVENT.Remove(OnTextChanged);
#endif
        SceneManager.sceneLoaded -= OnSceneLoaded;
    }

    void OnSceneLoaded(Scene scene, LoadSceneMode mode)
    {
        SweepNow("sceneLoaded:" + scene.name);
    }

    public void SweepNow(string reason)
    {
        int fixedCount = 0;
        foreach (Material m in Resources.FindObjectsOfTypeAll<Material>())
            if (Fix(m)) fixedCount++;
        if (fixedCount > 0)
            Debug.Log("[UnityMac] re-pointed " + fixedCount + " material(s) to Metal shader (" + reason + ")");
    }

#if HAS_TMP
    void OnTextChanged(UnityEngine.Object obj)
    {
        var text = obj as TMPro.TMP_Text;
        if (text == null) return;
        try
        {
            int fixedCount = 0;
            foreach (Material m in text.fontSharedMaterials)
                if (Fix(m)) fixedCount++;
            if (fixedCount > 0)
                Debug.Log("[UnityMac] re-pointed " + fixedCount + " material(s) of text '" + text.name + "' to Metal shader");
        }
        catch (Exception e)
        {
            if (!warned) { warned = true; Debug.LogWarning("[UnityMac] text hook: " + e); }
        }
    }
#endif

    void Update()
    {
        float t = Time.unscaledTime;
        if (t < next) return;
        next = t + (t < 60f ? 1f : 5f);
        SweepNow("periodic");
    }

    bool Fix(Material m)
    {
        if (m == null) return false;
        Shader s = m.shader;
        if (s == null) return false;
        Shader c;
        if (!canonical.TryGetValue(s, out c)) { c = Shader.Find(s.name); canonical.Add(s, c); }
        if (c == null || c == s || !c.isSupported) return false;
        m.shader = c;
        return true;
    }
}

public class UnityMacRuntime : MonoBehaviour
{
    const BindingFlags kAll = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance | BindingFlags.Static;

    IUnityPortProfile profile;
    int lastW, lastH;
    FullScreenMode lastMode = (FullScreenMode)(-1);
    int lastDisplayGen;
    int lastWakeGen;
    int lastFocusGen;
    int lastTextFocused = -1;
    float lastImeActiveTime = -10f;
    bool handlingSigterm;
    bool quittingSession;
    GameObject lastFocusedInputGo;
    GameObject pendingDeselectInputGo;

#if HAS_TMP
    MethodInfo mTmpAppendStr;
    readonly HashSet<int> hookedInputIds = new HashSet<int>();
    readonly List<TMPro.TMP_InputField> hookedInputs = new List<TMPro.TMP_InputField>();
    readonly Dictionary<int, string> pendingUnpairedSurrogateText = new Dictionary<int, string>();
    bool sanitizingInput;
#endif

    public string ProfileName
    {
        get { return profile != null ? profile.Name : "generic"; }
    }

    void Awake()
    {
        profile = DiscoverProfile();
        if (profile != null)
        {
            profile.Attach(this);
        }
    }

    static IUnityPortProfile DiscoverProfile()
    {
        try
        {
            Type iface = typeof(IUnityPortProfile);
            Type[] types = typeof(UnityMacBootstrap).Assembly.GetTypes();
            for (int i = 0; i < types.Length; i++)
            {
                Type t = types[i];
                if (t != null && !t.IsInterface && !t.IsAbstract && iface.IsAssignableFrom(t))
                {
                    return Activator.CreateInstance(t) as IUnityPortProfile;
                }
            }
        }
        catch (Exception e)
        {
            Debug.LogWarning("[UnityMac] profile discovery failed: " + e.Message);
        }
        return null;
    }

    void OnEnable()
    {
        lastDisplayGen = UnityMacNative.PollDisplayChange();
        int appActive;
        UnityMacNative.PollInterruptState(out lastWakeGen, out lastFocusGen, out appActive);
        AudioSettings.OnAudioConfigurationChanged += OnAudioConfigurationChanged;
        SceneManager.sceneLoaded += OnSceneLoaded;
        Application.wantsToQuit += OnApplicationWantsToQuit;
        if (profile != null) profile.OnEnable();
    }

    void OnDisable()
    {
        if (profile != null) profile.OnDisable();
        AudioSettings.OnAudioConfigurationChanged -= OnAudioConfigurationChanged;
        SceneManager.sceneLoaded -= OnSceneLoaded;
        Application.wantsToQuit -= OnApplicationWantsToQuit;
        UnityMacNative.SetTextInputFocused(0);
        UnityMacNative.SetContinuousScrollMode(0);
    }

    bool OnApplicationWantsToQuit()
    {
        int imported = UnityMacNative.ConsumeImportedSaves();
        if (imported != 0 && profile != null)
        {
            profile.OnPendingSaveImports(imported, true);
        }
        if (profile != null)
        {
            bool allow = profile.OnWantsToQuit(handlingSigterm);
            quittingSession = handlingSigterm || allow;
            return allow;
        }
        quittingSession = true;
        return true;
    }

    void OnSceneLoaded(Scene scene, LoadSceneMode mode)
    {
        SweepTmpInputFields();
        if (profile != null) profile.OnSceneLoaded(scene, mode);
    }

    public void OnAfterSceneLoad()
    {
        if (profile != null) profile.OnAfterSceneLoad();
        SweepTmpInputFields();
    }

    void OnAudioConfigurationChanged(bool deviceWasChanged)
    {
        Debug.Log("[UnityMac] audio configuration changed (deviceWasChanged=" + deviceWasChanged + ")");
        if (profile != null) profile.OnAudioConfigurationChanged(deviceWasChanged);
    }

    void OnGUI()
    {
        GUI.depth = -1000;
        Event e = Event.current;
        if (e == null) return;
        bool imeNow = !string.IsNullOrEmpty(Input.compositionString) || UnityMacNative.HasImeMarkedText() != 0;
        if (imeNow) lastImeActiveTime = Time.unscaledTime;
        bool imeRecent = imeNow || (Time.unscaledTime - lastImeActiveTime < 0.25f);

        if (profile != null)
        {
            profile.OnGUI(lastTextFocused == 1, imeNow, imeRecent);
            return;
        }

        if (lastTextFocused == 1) return;
        EventType et = e.type;
        if ((et == EventType.KeyUp || et == EventType.KeyDown) && imeRecent && IsGenericImeGuardedKey(e.keyCode))
        {
            e.Use();
        }
    }

    static bool IsGenericImeGuardedKey(KeyCode kc)
    {
        switch (kc)
        {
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

    public static string StripOrphanSurrogates(string s, int limit)
    {
        if (string.IsNullOrEmpty(s)) return s;
        var sb = new StringBuilder(s.Length);
        for (int i = 0; i < s.Length; i++)
        {
            char c = s[i];
            if (char.IsHighSurrogate(c))
            {
                if (i + 1 < s.Length && char.IsLowSurrogate(s[i + 1]))
                {
                    if (limit > 0 && sb.Length + 2 > limit) break;
                    sb.Append(c);
                    sb.Append(s[i + 1]);
                    i++;
                }
            }
            else if (!char.IsLowSurrogate(c))
            {
                if (limit > 0 && sb.Length + 1 > limit) break;
                sb.Append(c);
            }
        }
        return sb.Length == s.Length ? s : sb.ToString();
    }

#if HAS_TMP
    void SanitizeSingleInputField(TMPro.TMP_InputField inp, bool immediate)
    {
        if (sanitizingInput || inp == null) return;
        string val = inp.text;
        int id = inp.GetInstanceID();
        if (string.IsNullOrEmpty(val))
        {
            pendingUnpairedSurrogateText.Remove(id);
            return;
        }
        string clean = StripOrphanSurrogates(val, inp.characterLimit);
        if (ReferenceEquals(clean, val) || clean == val)
        {
            pendingUnpairedSurrogateText.Remove(id);
            return;
        }
        if (!immediate && inp.isFocused)
        {
            string prev;
            if (!pendingUnpairedSurrogateText.TryGetValue(id, out prev) || prev != val)
            {
                pendingUnpairedSurrogateText[id] = val;
                return;
            }
        }
        pendingUnpairedSurrogateText.Remove(id);
        sanitizingInput = true;
        try { inp.text = clean; }
        finally { sanitizingInput = false; }
    }

    void HookInputField(TMPro.TMP_InputField inp)
    {
        if (inp == null) return;
        int id = inp.GetInstanceID();
        if (!hookedInputIds.Add(id)) return;
        hookedInputs.Add(inp);

        TMPro.TMP_InputField.OnValidateInput prevValidator = inp.onValidateInput;
        inp.onValidateInput = (string text, int charIndex, char addedChar) =>
        {
            int limit = inp.characterLimit;
            int curLen = text != null ? text.Length : 0;
            if (char.IsHighSurrogate(addedChar))
            {
                if (text != null && charIndex > 0 && charIndex <= curLen && char.IsHighSurrogate(text[charIndex - 1]))
                    return '\0';
                if (limit > 0 && curLen + 2 > limit) return '\0';
            }
            else if (char.IsLowSurrogate(addedChar))
            {
                if (text == null || charIndex <= 0 || charIndex > curLen || !char.IsHighSurrogate(text[charIndex - 1]))
                    return '\0';
                if (charIndex < curLen && char.IsLowSurrogate(text[charIndex])) return '\0';
                if (limit > 0 && curLen + 1 > limit) return '\0';
            }
            else
            {
                if (text != null && charIndex > 0 && charIndex <= curLen && char.IsHighSurrogate(text[charIndex - 1]))
                    return '\0';
                if (limit > 0 && curLen + 1 > limit) return '\0';
            }
            return prevValidator != null ? prevValidator(text, charIndex, addedChar) : addedChar;
        };

        inp.onEndEdit.AddListener((string val) => SanitizeSingleInputField(inp, immediate: true));
    }

    void SanitizeHookedInputFields()
    {
        for (int i = hookedInputs.Count - 1; i >= 0; i--)
        {
            TMPro.TMP_InputField inp = hookedInputs[i];
            if (inp == null)
            {
                hookedInputs.RemoveAt(i);
                continue;
            }
            SanitizeSingleInputField(inp, immediate: !inp.isFocused);
        }
    }

    void ProcessQueuedTextEditAction(TMPro.TMP_InputField activeTmp)
    {
        int action = UnityMacNative.ConsumeTextEditAction();
        if (action == 0 || activeTmp == null || !activeTmp.isFocused) return;

        string cur = activeTmp.text ?? string.Empty;
        int a = Mathf.Clamp(activeTmp.selectionStringAnchorPosition, 0, cur.Length);
        int b = Mathf.Clamp(activeTmp.selectionStringFocusPosition, 0, cur.Length);
        int lo = Mathf.Min(a, b);
        int hi = Mathf.Max(a, b);

        switch (action)
        {
            case 1: // Cut
                if (hi > lo && !activeTmp.readOnly)
                {
                    GUIUtility.systemCopyBuffer = cur.Substring(lo, hi - lo);
                    activeTmp.text = cur.Remove(lo, hi - lo);
                    activeTmp.stringPosition = lo;
                    activeTmp.selectionStringAnchorPosition = lo;
                    activeTmp.selectionStringFocusPosition = lo;
                }
                break;
            case 2: // Copy
                if (hi > lo)
                {
                    GUIUtility.systemCopyBuffer = cur.Substring(lo, hi - lo);
                }
                break;
            case 3: // Paste
                if (!activeTmp.readOnly)
                {
                    string clip = GUIUtility.systemCopyBuffer;
                    if (!string.IsNullOrEmpty(clip))
                    {
                        if (mTmpAppendStr == null)
                            mTmpAppendStr = typeof(TMPro.TMP_InputField).GetMethod("Append", kAll, null, new[] { typeof(string) }, null);
                        if (mTmpAppendStr != null)
                        {
                            mTmpAppendStr.Invoke(activeTmp, new object[] { clip });
                        }
                        else
                        {
                            if (hi > lo) cur = cur.Remove(lo, hi - lo);
                            string merged = cur.Insert(Mathf.Clamp(lo, 0, cur.Length), clip);
                            activeTmp.text = StripOrphanSurrogates(merged, activeTmp.characterLimit);
                        }
                    }
                }
                break;
            case 4: // SelectAll
                activeTmp.selectionStringAnchorPosition = 0;
                activeTmp.selectionStringFocusPosition = cur.Length;
                break;
        }
    }
#endif

    public void SweepTmpInputFields()
    {
#if HAS_TMP
        foreach (TMPro.TMP_InputField inp in Resources.FindObjectsOfTypeAll<TMPro.TMP_InputField>())
        {
            HookInputField(inp);
        }
#endif
    }

    void UpdateTextInputFocusState()
    {
        int focused = 0;
#if HAS_TMP
        TMPro.TMP_InputField focusedTmp = null;
#endif
        var es = UnityEngine.EventSystems.EventSystem.current;

        if (pendingDeselectInputGo != null && es != null)
        {
            bool navHeld = Input.GetKey(KeyCode.Escape) || Input.GetKey(KeyCode.Return) || Input.GetKey(KeyCode.KeypadEnter);
            if (!navHeld)
            {
                if (es.currentSelectedGameObject == pendingDeselectInputGo)
                {
                    bool stillFocused = false;
#if HAS_TMP
                    var checkTmp = pendingDeselectInputGo.GetComponent<TMPro.TMP_InputField>();
                    if (checkTmp != null && checkTmp.isFocused) stillFocused = true;
#endif
                    var checkUi = pendingDeselectInputGo.GetComponent<UnityEngine.UI.InputField>();
                    if (checkUi != null && checkUi.isFocused) stillFocused = true;
                    if (!stillFocused)
                    {
                        es.SetSelectedGameObject(null);
                    }
                }
                pendingDeselectInputGo = null;
            }
        }

        if (es != null)
        {
            GameObject sel = es.currentSelectedGameObject;
            if (sel != null)
            {
                bool matchedTmp = false;
#if HAS_TMP
                var tmpInput = sel.GetComponent<TMPro.TMP_InputField>();
                if (tmpInput != null)
                {
                    matchedTmp = true;
                    HookInputField(tmpInput);
                    if (tmpInput.isFocused)
                    {
                        focused = 1;
                        focusedTmp = tmpInput;
                        lastFocusedInputGo = sel;
                        pendingDeselectInputGo = null;
                    }
                }
#endif
                if (!matchedTmp)
                {
                    var uiInput = sel.GetComponent<UnityEngine.UI.InputField>();
                    if (uiInput != null && uiInput.isFocused)
                    {
                        focused = 1;
                        lastFocusedInputGo = sel;
                        pendingDeselectInputGo = null;
                    }
                }
            }
        }

        if (focused != lastTextFocused)
        {
            if (lastTextFocused == 1 && focused == 0 && lastFocusedInputGo != null)
            {
                pendingDeselectInputGo = lastFocusedInputGo;
            }
            lastTextFocused = focused;
            UnityMacNative.SetTextInputFocused(focused);
        }

#if HAS_TMP
        if (focusedTmp != null)
        {
            ProcessQueuedTextEditAction(focusedTmp);
        }
        else
        {
            UnityMacNative.ConsumeTextEditAction();
        }
#else
        UnityMacNative.ConsumeTextEditAction();
#endif
    }

    void HandleSigtermIfRequested()
    {
        if (handlingSigterm || UnityMacNative.PollSigterm() == 0) return;
        handlingSigterm = true;
        quittingSession = true;
        Debug.Log("[UnityMac] SIGTERM received: flushing state and exiting cleanly");
        try
        {
            int imported = UnityMacNative.ConsumeImportedSaves();
            if (imported != 0 && profile != null)
            {
                profile.OnPendingSaveImports(imported, true);
            }
            if (profile != null)
            {
                profile.OnSigtermFlush();
            }
        }
        catch (Exception e)
        {
            Debug.LogWarning("[UnityMac] SIGTERM flush warning: " + e.Message);
        }
        UnityMacNative.CompleteSigtermFlush();
        Application.Quit(0);
    }

    void RefreshDisplayMetrics()
    {
        Resolution cur = Screen.currentResolution;
        if (profile != null)
        {
            profile.OnDisplayMetricsChanged(cur);
        }
        if (Screen.fullScreen)
        {
            if (cur.width > 0 && cur.height > 0 && (Screen.width != cur.width || Screen.height != cur.height))
                Screen.SetResolution(cur.width, cur.height, Screen.fullScreenMode);
        }
        else
        {
            UnityMacNative.ClampWindow(0);
        }
    }

    void Update()
    {
        UnityMacBootstrap.EnforceSilentAudioIfNeeded();

        if (profile != null)
        {
            profile.OnPreUpdate(handlingSigterm);
        }
        int importedFlags = UnityMacNative.ConsumeImportedSaves();
        if (importedFlags != 0 && profile != null)
        {
            profile.OnPendingSaveImports(importedFlags, handlingSigterm || quittingSession);
        }

        HandleSigtermIfRequested();
        if (handlingSigterm) return;

        UpdateTextInputFocusState();
        if (!string.IsNullOrEmpty(Input.compositionString)) lastImeActiveTime = Time.unscaledTime;

        if (profile != null)
        {
            profile.OnActiveUpdate();
        }

        if (Screen.width != lastW || Screen.height != lastH || Screen.fullScreenMode != lastMode)
        {
            bool wasFS = lastMode != (FullScreenMode)(-1) && lastMode != FullScreenMode.Windowed;
            bool nowWin = Screen.fullScreenMode == FullScreenMode.Windowed;
            lastW = Screen.width; lastH = Screen.height; lastMode = Screen.fullScreenMode;
            Debug.Log("[UnityMac] screen " + lastW + "x" + lastH + " " + lastMode);
            if (nowWin) UnityMacNative.ClampWindow(wasFS ? 1 : 0);
        }

        int dgen = UnityMacNative.PollDisplayChange();
        if (dgen != lastDisplayGen)
        {
            lastDisplayGen = dgen;
            RefreshDisplayMetrics();
        }

        int wgen, fgen, appActive;
        UnityMacNative.PollInterruptState(out wgen, out fgen, out appActive);
        if (fgen != lastFocusGen)
        {
            lastFocusGen = fgen;
            if (profile != null) profile.OnFocusChanged(appActive != 0);
        }
        if (wgen != lastWakeGen)
        {
            lastWakeGen = wgen;
            if (profile != null) profile.OnSystemWake();
        }
    }

    void LateUpdate()
    {
        UnityMacBootstrap.EnforceSilentAudioIfNeeded();
        if (handlingSigterm || quittingSession) return;
#if HAS_TMP
        SanitizeHookedInputFields();
#endif
    }
}
