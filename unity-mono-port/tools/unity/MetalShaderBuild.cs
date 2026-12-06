// Batch-mode helpers that compile the game's shaders for Metal (see build_shaders.sh).
using System.Collections.Generic;
using System.IO;
using System.Linq;
using UnityEditor;
using UnityEditor.Build.Reporting;
using UnityEditor.SceneManagement;
using UnityEngine;
using UnityEngine.Rendering;

public static class MetalShaderBuild
{
    public static void ImportTMP()
    {
        string pkg = Path.GetFullPath("Packages/com.unity.textmeshpro/Package Resources/TMP Essential Resources.unitypackage");
        AssetDatabase.ImportPackage(pkg, false);
        AssetDatabase.Refresh();
        Debug.Log("[MetalShaderBuild] imported " + pkg);
    }

    public static void Build()
    {
        string[] args = System.Environment.GetCommandLineArgs();
        string[] names = File.ReadAllLines(Arg(args, "-shaderList")).Where(l => l.Trim().Length > 0).ToArray();
        var shaders = new List<Shader>();
        var missing = new List<string>();
        foreach (string n in names) { Shader s = Shader.Find(n); if (s) shaders.Add(s); else missing.Add(n); }
        if (missing.Count > 0) { Debug.LogError("[MetalShaderBuild] missing: " + string.Join(" | ", missing)); EditorApplication.Exit(2); return; }

        var so = new SerializedObject(AssetDatabase.LoadAllAssetsAtPath("ProjectSettings/GraphicsSettings.asset")[0]);
        SerializedProperty arr = so.FindProperty("m_AlwaysIncludedShaders");
        arr.ClearArray();
        for (int i = 0; i < shaders.Count; i++) { arr.InsertArrayElementAtIndex(i); arr.GetArrayElementAtIndex(i).objectReferenceValue = shaders[i]; }
        foreach (string p in new[] { "m_LightmapStripping", "m_FogStripping" }) so.FindProperty(p).intValue = 1;
        foreach (string p in new[] { "m_LightmapKeepPlain", "m_LightmapKeepDirCombined", "m_LightmapKeepDynamicPlain",
                                     "m_LightmapKeepDynamicDirCombined", "m_LightmapKeepShadowMask", "m_LightmapKeepSubtractive",
                                     "m_FogKeepLinear", "m_FogKeepExp", "m_FogKeepExp2" })
            so.FindProperty(p).boolValue = true;
        so.FindProperty("m_InstancingStripping").intValue = 2;
        so.ApplyModifiedPropertiesWithoutUndo();
        AssetDatabase.SaveAssets();

        PlayerSettings.SetUseDefaultGraphicsAPIs(BuildTarget.StandaloneOSX, false);
        PlayerSettings.SetGraphicsAPIs(BuildTarget.StandaloneOSX, new[] { GraphicsDeviceType.Metal });
        PlayerSettings.SetScriptingBackend(BuildTargetGroup.Standalone, ScriptingImplementation.Mono2x);

        var scene = EditorSceneManager.NewScene(NewSceneSetup.EmptyScene, NewSceneMode.Single);
        EditorSceneManager.SaveScene(scene, "Assets/Empty.unity");
        BuildReport r = BuildPipeline.BuildPlayer(new BuildPlayerOptions {
            scenes = new[] { "Assets/Empty.unity" }, locationPathName = Arg(args, "-out"),
            target = BuildTarget.StandaloneOSX, options = BuildOptions.None });
        Debug.Log("[MetalShaderBuild] " + r.summary.result + " shaders=" + shaders.Count + " errors=" + r.summary.totalErrors);
        EditorApplication.Exit(r.summary.result == BuildResult.Succeeded ? 0 : 1);
    }

    static string Arg(string[] a, string k) { int i = System.Array.IndexOf(a, k); return i >= 0 && i + 1 < a.Length ? a[i + 1] : null; }
}
