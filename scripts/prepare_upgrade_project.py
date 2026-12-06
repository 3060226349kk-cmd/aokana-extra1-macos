#!/usr/bin/env python3
"""Prepare Unity 2021.3.15f1 upgrade project for Aokana EXTRA1 from AssetRipper export."""
import json
import os
import re
import shutil
import sys

PORT_DIR = os.environ.get("PROJ_DIR", os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
BUILD_DIR = os.path.join(PORT_DIR, "build")
RIPPED = os.path.join(BUILD_DIR, "ripped_project", "ExportedProject")
PROJ = os.path.join(BUILD_DIR, "upgrade_proj")
PATCHED_AC = os.path.join(BUILD_DIR, "patched_dlls", "AokanaGame.dll")
PATCHED_FP = os.path.join(BUILD_DIR, "patched_dlls", "AokanaFirstpass.dll")
CUSTOM_SHADERS = os.path.join(BUILD_DIR, "extra2_ref_shaders")
TMP_SHADERS = os.path.join(BUILD_DIR, "tmp_shaders_ref", "Assets", "TextMesh Pro", "Shaders")

# Exact old-DLL (guid, fileID) -> UPM .cs.meta GUID mappings verified via MD4
OLD_TMP_GUID = "67dfb1fdfb2b407222eda8e23ac8b724"
OLD_UI_GUID = "d3e719b59ab71ba3f6b398058c866280"

SCRIPT_REMAP = {
    (OLD_TMP_GUID, -667331979): "71c1514a6bd24e1e882cebbe1904ce04",   # TMPro.TMP_FontAsset
    (OLD_TMP_GUID, -1620774994): "2da0c512f12947e489f739169773d7ca",  # TMPro.TMP_InputField
    (OLD_TMP_GUID, -395462249): "2705215ac5b84b70bacc50632be6e391",   # TMPro.TMP_Settings
    (OLD_TMP_GUID, -1936749209): "ab2114bdc8544297b417dfefe9f1e410",  # TMPro.TMP_StyleSheet
    (OLD_TMP_GUID, 1453722849): "f4688fdb7df04437aeb418b961361dc5",   # TMPro.TextMeshProUGUI
    (OLD_UI_GUID, -619905303): "76c392e42b5098c458856cdf6ecaaaa1",    # EventSystem
    (OLD_UI_GUID, -1862395651): "d0b148fe25e99eb48b9724523833bab1",   # EventTrigger
    (OLD_UI_GUID, 1077351063): "4f231c4fb786f3946a6b90b886c48677",    # StandaloneInputModule
    (OLD_UI_GUID, 1392445389): "4e29b1a8efbd4b44bb3f3716e73f07ff",    # Button
    (OLD_UI_GUID, 1980459831): "0cd44c1031e13a943bb63640046fad76",    # CanvasScaler
    (OLD_UI_GUID, 1301386320): "dc42784cf147c0c48a680349fa168899",    # GraphicRaycaster
    (OLD_UI_GUID, -765806418): "fe87c0e1cc204ed48ad3b37840f39efc",    # Image
    (OLD_UI_GUID, -900027084): "e19747de3f5aca642ab2be37e372fb86",    # Outline
    (OLD_UI_GUID, -98529514): "1344c3c82d62a2a41a3576d8abb8e3ea",     # RawImage
    (OLD_UI_GUID, -146154839): "3312d7739989d2b4e91e6319e9a96d76",    # RectMask2D
    (OLD_UI_GUID, -2061169968): "2a4db7a114972834c8e4117be1d82ba3",   # Scrollbar
    (OLD_UI_GUID, 1573420865): "cfabb0440166ab443bba8876756fdfa9",    # Shadow
    (OLD_UI_GUID, 708705254): "5f7201a12d95ffc409449d95f23cf332",     # Text
}

TMP_SHADER_MAP = {
    "tmp_bitmap-custom-atlas.shader": "TMP_Bitmap-Custom-Atlas.shader",
    "tmp_bitmap-mobile.shader": "TMP_Bitmap-Mobile.shader",
    "tmp_bitmap.shader": "TMP_Bitmap.shader",
    "tmp_sdf overlay.shader": "TMP_SDF Overlay.shader",
    "tmp_sdf-mobile masking.shader": "TMP_SDF-Mobile Masking.shader",
    "tmp_sdf-mobile overlay.shader": "TMP_SDF-Mobile Overlay.shader",
    "tmp_sdf-mobile.shader": "TMP_SDF-Mobile.shader",
    "tmp_sdf-surface-mobile.shader": "TMP_SDF-Surface-Mobile.shader",
    "tmp_sdf-surface.shader": "TMP_SDF-Surface.shader",
    "tmp_sdf.shader": "TMP_SDF.shader",
    "tmp_sprite.shader": "TMP_Sprite.shader",
}

SDF_ATLASES = [
    ("Assets/Resources/font/NotoSansCJK-Medium SDF Atlas.png.meta", 4096),
    ("Assets/Resources/font/SourceHanSansSC-Bold SDF Atlas.png.meta", 4096),
    ("Assets/Resources/font/SourceHanSerifSC-Bold SDF Atlas.png.meta", 4096),
    ("Assets/Resources/ui/NwRodinPNDB SDF Atlas.png.meta", 512),
]

UPGRADE_EDITOR_CS = r'''using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using TMPro;
using UnityEditor;
using UnityEditor.Build.Reporting;
using UnityEditor.SceneManagement;
using UnityEngine;
using UnityEngine.Rendering;
using UnityEngine.SceneManagement;

public static class UpgradePlayerBuild
{
    static string Arg(string[] a, string k)
    {
        int i = Array.IndexOf(a, k);
        return i >= 0 && i + 1 < a.Length ? a[i + 1] : null;
    }

    static int CountMissingScriptsInHierarchy(GameObject root, string context)
    {
        int missing = 0;
        foreach (Transform t in root.GetComponentsInChildren<Transform>(true))
        {
            var comps = t.gameObject.GetComponents<Component>();
            for (int i = 0; i < comps.Length; i++)
            {
                if (comps[i] == null)
                {
                    Debug.LogError("[UpgradePlayerBuild] Missing Script on " + context + " -> " + GetPath(t));
                    missing++;
                }
            }
        }
        return missing;
    }

    static string GetPath(Transform t)
    {
        var parts = new List<string>();
        while (t != null) { parts.Add(t.name); t = t.parent; }
        parts.Reverse();
        return string.Join("/", parts);
    }

    public static void Build()
    {
        try
        {
            BuildImpl();
        }
        catch (Exception ex)
        {
            Debug.LogError("[UpgradePlayerBuild] Unhandled exception: " + ex);
            EditorApplication.Exit(10);
        }
    }

    static void BuildImpl()
    {
        string[] args = Environment.GetCommandLineArgs();
        string outPath = Arg(args, "-out");
        string shaderListPath = Arg(args, "-shaderList");
        if (string.IsNullOrEmpty(outPath))
        {
            Debug.LogError("[UpgradePlayerBuild] Missing -out argument");
            EditorApplication.Exit(2);
            return;
        }

        // 1. Verify 0 Missing Scripts in Assets/Scenes/main.unity and all prefabs in Assets/Resources/
        var scene = EditorSceneManager.OpenScene("Assets/Scenes/main.unity", OpenSceneMode.Single);
        int missingScripts = 0;
        int totalGOs = 0;
        var uniqueNames = new HashSet<string>();
        foreach (var root in scene.GetRootGameObjects())
        {
            missingScripts += CountMissingScriptsInHierarchy(root, "scene:main");
            foreach (var t in root.GetComponentsInChildren<Transform>(true))
            {
                totalGOs++;
                uniqueNames.Add(t.gameObject.name);
            }
        }
        Debug.Log("[UpgradePlayerBuild] Scene main.unity: totalGOs=" + totalGOs + " uniqueNames=" + uniqueNames.Count + " missingScripts=" + missingScripts);

        foreach (string guid in AssetDatabase.FindAssets("t:Prefab", new[] { "Assets/Resources" }))
        {
            string p = AssetDatabase.GUIDToAssetPath(guid);
            var go = AssetDatabase.LoadAssetAtPath<GameObject>(p);
            if (go != null)
                missingScripts += CountMissingScriptsInHierarchy(go, "prefab:" + p);
        }

        if (missingScripts > 0)
        {
            Debug.LogError("[UpgradePlayerBuild] Aborting due to " + missingScripts + " missing scripts!");
            EditorApplication.Exit(3);
            return;
        }

        // 2. Upgrade & verify all 4 TMP_FontAssets (TMP 1.x -> TMP 3.0.6 v1.1.0)
        Shader sdfShader = Shader.Find("TextMeshPro/Distance Field");
        if (sdfShader == null)
        {
            Debug.LogError("[UpgradePlayerBuild] Shader TextMeshPro/Distance Field not found!");
            EditorApplication.Exit(4);
            return;
        }

        string[] fontPaths = new[]
        {
            "Assets/Resources/font/NotoSansCJK-Medium SDF.asset",
            "Assets/Resources/font/SourceHanSansSC-Bold SDF.asset",
            "Assets/Resources/font/SourceHanSerifSC-Bold SDF.asset",
            "Assets/Resources/ui/NwRodinPNDB SDF.asset",
        };
        foreach (string fp in fontPaths)
        {
            var fa = AssetDatabase.LoadAssetAtPath<TMP_FontAsset>(fp);
            if (fa == null)
            {
                Debug.LogError("[UpgradePlayerBuild] Failed to load TMP_FontAsset: " + fp);
                EditorApplication.Exit(5);
                return;
            }
            fa.ReadFontAssetDefinition();
            if (fa.material != null && (fa.material.shader == null || fa.material.shader.name != "TextMeshPro/Distance Field"))
            {
                fa.material.shader = sdfShader;
                EditorUtility.SetDirty(fa.material);
            }
            EditorUtility.SetDirty(fa);
            var tex = fa.atlasTexture;
            Debug.Log(string.Format(
                "[UpgradePlayerBuild] Font {0}: ver={1} glyphs={2} chars={3} atlas={4}x{5} fmt={6} mat={7} shader={8}",
                fa.name, fa.version,
                fa.glyphTable != null ? fa.glyphTable.Count : -1,
                fa.characterTable != null ? fa.characterTable.Count : -1,
                tex != null ? tex.width : 0,
                tex != null ? tex.height : 0,
                tex != null ? tex.format.ToString() : "null",
                fa.material != null ? fa.material.name : "null",
                fa.material != null && fa.material.shader != null ? fa.material.shader.name : "null"));
        }

        // Ensure every font preset material also uses TextMeshPro/Distance Field
        foreach (string guid in AssetDatabase.FindAssets("t:Material", new[] { "Assets/Resources/font", "Assets/Resources/ui" }))
        {
            string mp = AssetDatabase.GUIDToAssetPath(guid);
            var mat = AssetDatabase.LoadAssetAtPath<Material>(mp);
            if (mat != null && (mat.shader == null || !mat.shader.name.StartsWith("TextMeshPro/")))
            {
                Debug.Log("[UpgradePlayerBuild] Reassigning SDF shader on material: " + mp);
                mat.shader = sdfShader;
                EditorUtility.SetDirty(mat);
            }
        }

        // Verify TMP Settings & Default Style Sheet
        var tmpSettings = AssetDatabase.LoadAssetAtPath<TMP_Settings>("Assets/Resources/TMP Settings.asset");
        if (tmpSettings == null)
        {
            Debug.LogError("[UpgradePlayerBuild] Failed to load TMP Settings.asset");
            EditorApplication.Exit(6);
            return;
        }
        EditorUtility.SetDirty(tmpSettings);
        EditorSceneManager.MarkSceneDirty(scene);
        EditorSceneManager.SaveScene(scene);
        AssetDatabase.SaveAssets();

        // 3. Configure GraphicsSettings.m_AlwaysIncludedShaders + disable shader stripping
        var desiredShaders = new SortedSet<string>(StringComparer.Ordinal)
        {
            "BlurHorizontal",
            "TexBlend",
            "TexDesat",
            "TexInvert",
            "TexMask",
            "TexStatic",
            "TexStaticAdd",
            "TexStaticMultiply",
            "TexWhiteout",
            "TextMeshPro/Bitmap",
            "TextMeshPro/Bitmap Custom Atlas",
            "TextMeshPro/Distance Field",
            "TextMeshPro/Distance Field (Surface)",
            "TextMeshPro/Distance Field Overlay",
            "TextMeshPro/Mobile/Bitmap",
            "TextMeshPro/Mobile/Distance Field",
            "TextMeshPro/Mobile/Distance Field (Surface)",
            "TextMeshPro/Mobile/Distance Field - Masking",
            "TextMeshPro/Mobile/Distance Field Overlay",
            "TextMeshPro/Sprite",
            "Unlit/Transparent",
            "UI/Default",
            "UI/DefaultETC1",
            "Sprites/Default",
            "Sprites/Mask",
            "Hidden/VideoDecode",
            "Hidden/VideoDecodeOSX",
            "Hidden/VideoComposite",
            "Hidden/BlitCopy",
            "Hidden/BlitCopyDepth",
            "Hidden/BlitCopyWithDepth",
            "Hidden/ConvertTexture",
            "Hidden/Internal-GUITexture",
            "Hidden/Internal-GUITextureClip",
            "Hidden/Internal-GUITextureClipText",
            "Hidden/Internal-GUITextureBlit",
            "Hidden/Internal-GUIRoundedRect",
            "Hidden/Internal-StencilWrite",
        };
        if (!string.IsNullOrEmpty(shaderListPath) && File.Exists(shaderListPath))
        {
            foreach (string line in File.ReadAllLines(shaderListPath))
            {
                string trimmed = line.Trim();
                if (!string.IsNullOrEmpty(trimmed)) desiredShaders.Add(trimmed);
            }
        }

        var foundShaders = new List<Shader>();
        var notFound = new List<string>();
        foreach (string sn in desiredShaders)
        {
            Shader s = Shader.Find(sn);
            if (s != null) foundShaders.Add(s);
            else notFound.Add(sn);
        }
        Debug.Log("[UpgradePlayerBuild] AlwaysIncludedShaders resolved=" + foundShaders.Count + " skipped_legacy=" + notFound.Count + (notFound.Count > 0 ? " (" + string.Join(", ", notFound) + ")" : ""));

        var gfxObj = AssetDatabase.LoadAllAssetsAtPath("ProjectSettings/GraphicsSettings.asset")[0];
        var so = new SerializedObject(gfxObj);
        SerializedProperty arr = so.FindProperty("m_AlwaysIncludedShaders");
        arr.ClearArray();
        for (int i = 0; i < foundShaders.Count; i++)
        {
            arr.InsertArrayElementAtIndex(i);
            arr.GetArrayElementAtIndex(i).objectReferenceValue = foundShaders[i];
        }
        foreach (string p in new[] { "m_LightmapStripping", "m_FogStripping" })
        {
            var prop = so.FindProperty(p);
            if (prop != null) prop.intValue = 1;
        }
        foreach (string p in new[]
        {
            "m_LightmapKeepPlain", "m_LightmapKeepDirCombined", "m_LightmapKeepDynamicPlain",
            "m_LightmapKeepDynamicDirCombined", "m_LightmapKeepShadowMask", "m_LightmapKeepSubtractive",
            "m_FogKeepLinear", "m_FogKeepExp", "m_FogKeepExp2"
        })
        {
            var prop = so.FindProperty(p);
            if (prop != null) prop.boolValue = true;
        }
        var inst = so.FindProperty("m_InstancingStripping");
        if (inst != null) inst.intValue = 2;
        var vidMode = so.FindProperty("m_VideoShadersIncludeMode");
        if (vidMode != null) vidMode.intValue = 2; // VideoShadersIncludeMode.Always
        so.ApplyModifiedPropertiesWithoutUndo();

        // 3b. Verify RenderTextures have valid non-None GraphicsFormat (AssetRipper 2017->2021 bug guard)
        foreach (string guid in AssetDatabase.FindAssets("t:RenderTexture", new[] { "Assets/RenderTexture" }))
        {
            string rtp = AssetDatabase.GUIDToAssetPath(guid);
            var rt = AssetDatabase.LoadAssetAtPath<RenderTexture>(rtp);
            if (rt == null || rt.graphicsFormat == UnityEngine.Experimental.Rendering.GraphicsFormat.None)
            {
                Debug.LogError("[UpgradePlayerBuild] Invalid RenderTexture graphicsFormat=None: " + rtp);
                EditorApplication.Exit(7);
                return;
            }
            Debug.Log("[UpgradePlayerBuild] RenderTexture OK: " + rtp + " " + rt.width + "x" + rt.height + " gfxFmt=" + rt.graphicsFormat);
        }

        // 4. Configure PlayerSettings for StandaloneOSX arm64 Metal Mono2x
        PlayerSettings.companyName = "NekoNyanSoft";
        PlayerSettings.productName = "AokanaEXTRA1";
        PlayerSettings.SetUseDefaultGraphicsAPIs(BuildTarget.StandaloneOSX, false);
        PlayerSettings.SetGraphicsAPIs(BuildTarget.StandaloneOSX, new[] { GraphicsDeviceType.Metal });
        PlayerSettings.SetScriptingBackend(BuildTargetGroup.Standalone, ScriptingImplementation.Mono2x);
        PlayerSettings.SetApiCompatibilityLevel(BuildTargetGroup.Standalone, ApiCompatibilityLevel.NET_4_6);
        PlayerSettings.SetManagedStrippingLevel(BuildTargetGroup.Standalone, ManagedStrippingLevel.Disabled);
        PlayerSettings.stripEngineCode = false;
        PlayerSettings.fullScreenMode = FullScreenMode.Windowed;
        PlayerSettings.defaultIsNativeResolution = false;
        PlayerSettings.defaultScreenWidth = 1280;
        PlayerSettings.defaultScreenHeight = 720;
        PlayerSettings.resizableWindow = true;
        PlayerSettings.runInBackground = true;
        PlayerSettings.colorSpace = ColorSpace.Gamma;

        // Target Apple Silicon arm64
        EditorUserBuildSettings.SetPlatformSettings("OSXUniversal", "Architecture", "ARM64");
        AssetDatabase.SaveAssets();

        // Ensure output parent directory exists
        string outDir = Path.GetDirectoryName(outPath);
        if (!string.IsNullOrEmpty(outDir) && !Directory.Exists(outDir))
            Directory.CreateDirectory(outDir);

        // 5. Build StandaloneOSX Metal player
        BuildReport report = BuildPipeline.BuildPlayer(new BuildPlayerOptions
        {
            scenes = new[] { "Assets/Scenes/main.unity" },
            locationPathName = outPath,
            target = BuildTarget.StandaloneOSX,
            options = BuildOptions.CompressWithLz4HC,
        });

        Debug.Log(string.Format(
            "[UpgradePlayerBuild] Build result={0} totalErrors={1} totalWarnings={2} totalSize={3} out={4}",
            report.summary.result, report.summary.totalErrors, report.summary.totalWarnings,
            report.summary.totalSize, outPath));
        EditorApplication.Exit(report.summary.result == BuildResult.Succeeded && report.summary.totalErrors == 0 ? 0 : 1);
    }
}
'''


def main():
    assert os.path.isdir(RIPPED), f"Missing ripped project: {RIPPED}"
    assert os.path.isfile(PATCHED_AC), f"Missing patched Assembly-CSharp.dll: {PATCHED_AC}"
    assert os.path.isdir(CUSTOM_SHADERS), f"Missing custom shaders: {CUSTOM_SHADERS}"
    assert os.path.isdir(TMP_SHADERS), f"Missing TMP shaders: {TMP_SHADERS}"

    if os.path.exists(PROJ):
        shutil.rmtree(PROJ)
    shutil.copytree(RIPPED, PROJ)
    print(f"[prepare] copied ripped project -> {PROJ}")

    # 1. Clean Assets/Plugins: keep only game + 3rd party DLLs, rename reserved Assembly-CSharp* to
    #    AokanaGame.dll / AokanaFirstpass.dll (preserving exact .meta GUIDs!) so Unity 2021.3 Editor loads them.
    plugins_dir = os.path.join(PROJ, "Assets", "Plugins")
    keep_dlls = {"Assembly-CSharp.dll", "Assembly-CSharp-firstpass.dll", "NVorbis.dll"}
    for fn in sorted(os.listdir(plugins_dir)):
        base = fn[:-5] if fn.endswith(".meta") else fn
        if base not in keep_dlls:
            os.remove(os.path.join(plugins_dir, fn))
    # Rename Assembly-CSharp.dll -> AokanaGame.dll (preserving .meta GUID!)
    os.remove(os.path.join(plugins_dir, "Assembly-CSharp.dll"))
    os.remove(os.path.join(plugins_dir, "Assembly-CSharp-firstpass.dll"))
    shutil.copy2(PATCHED_AC, os.path.join(plugins_dir, "AokanaGame.dll"))
    shutil.copy2(PATCHED_FP, os.path.join(plugins_dir, "AokanaFirstpass.dll"))
    os.rename(os.path.join(plugins_dir, "Assembly-CSharp.dll.meta"), os.path.join(plugins_dir, "AokanaGame.dll.meta"))
    os.rename(os.path.join(plugins_dir, "Assembly-CSharp-firstpass.dll.meta"), os.path.join(plugins_dir, "AokanaFirstpass.dll.meta"))
    for dll in ("AokanaGame.dll", "AokanaFirstpass.dll", "NVorbis.dll"):
        meta_path = os.path.join(plugins_dir, dll + ".meta")
        txt = open(meta_path, encoding="utf-8").read()
        txt_new = re.sub(
            r"(Editor:\s*Editor\s*\n\s*second:\s*\n\s*enabled:\s*)0",
            r"\g<1>1",
            txt,
        )
        # Prevent UPM packages (e.g. com.unity.ugui SelectableEditor) from auto-referencing
        # global-namespace classes like EXTRA1's ::Animator in AokanaGame.dll
        if dll == "AokanaGame.dll":
            txt_new = re.sub(r"(\n\s*isExplicitlyReferenced:\s*)0", r"\g<1>1", txt_new)
        assert txt_new != txt or "enabled: 1" in txt, f"Failed to enable Editor in {meta_path}"
        open(meta_path, "w", encoding="utf-8").write(txt_new)
    print("[prepare] cleaned Assets/Plugins & installed AokanaGame.dll + AokanaFirstpass.dll (exact GUIDs preserved)")

    # 2. Update Packages/manifest.json with UPM com.unity.ugui + com.unity.textmeshpro
    manifest_path = os.path.join(PROJ, "Packages", "manifest.json")
    manifest = json.load(open(manifest_path, encoding="utf-8"))
    deps = manifest.setdefault("dependencies", {})
    deps["com.unity.ugui"] = "1.0.0"
    deps["com.unity.textmeshpro"] = "3.0.6"
    json.dump(manifest, open(manifest_path, "w", encoding="utf-8"), indent=2)
    print("[prepare] updated Packages/manifest.json with ugui 1.0.0 + textmeshpro 3.0.6")

    # 3. Remap all Unity.TextMeshPro.dll & UnityEngine.UI.dll m_Script refs to UPM .cs.meta GUIDs
    pat = re.compile(r"m_Script:\s*\{fileID:\s*(-?\d+),\s*guid:\s*([0-9a-f]{32}),\s*type:\s*(\d+)\}")
    remapped_count = 0
    files_touched = 0
    for root, _, files in os.walk(os.path.join(PROJ, "Assets")):
        for fn in files:
            if not fn.endswith((".unity", ".prefab", ".asset")):
                continue
            p = os.path.join(root, fn)
            txt = open(p, encoding="utf-8", errors="ignore").read()
            if OLD_TMP_GUID not in txt and OLD_UI_GUID not in txt:
                continue

            def repl(m):
                nonlocal remapped_count
                fid = int(m.group(1))
                g = m.group(2)
                if (g, fid) in SCRIPT_REMAP:
                    remapped_count += 1
                    return f"m_Script: {{fileID: 11500000, guid: {SCRIPT_REMAP[(g, fid)]}, type: 3}}"
                return m.group(0)

            new_txt = pat.sub(repl, txt)
            assert OLD_TMP_GUID not in new_txt, f"Unmapped TMP ref left in {p}"
            assert OLD_UI_GUID not in new_txt, f"Unmapped UI ref left in {p}"
            open(p, "w", encoding="utf-8").write(new_txt)
            files_touched += 1
    print(f"[prepare] remapped {remapped_count} UGUI/TMP m_Script references across {files_touched} files")

    # 4. Replace 9 dummy custom shaders (preserving existing .meta GUIDs)
    shader_dir = os.path.join(PROJ, "Assets", "Shader")
    replaced_custom = 0
    for fn in sorted(os.listdir(CUSTOM_SHADERS)):
        if not fn.endswith(".shader"):
            continue
        dst = os.path.join(shader_dir, fn)
        assert os.path.isfile(dst), f"Expected exported dummy shader at {dst}"
        shutil.copy2(os.path.join(CUSTOM_SHADERS, fn), dst)
        replaced_custom += 1
    assert replaced_custom == 9, f"Expected 9 custom shaders, replaced {replaced_custom}"
    print(f"[prepare] replaced {replaced_custom} custom shaders (preserving .meta GUIDs)")

    # 5. Replace 11 dummy TMP shaders (preserving existing .meta GUIDs) + install 4 .cginc files
    res_shaders = os.path.join(PROJ, "Assets", "Resources", "shaders")
    for dst_name, src_name in TMP_SHADER_MAP.items():
        dst = os.path.join(res_shaders, dst_name)
        src = os.path.join(TMP_SHADERS, src_name)
        assert os.path.isfile(dst), f"Expected exported TMP shader: {dst}"
        assert os.path.isfile(src), f"Expected real TMP 3.0.6 shader: {src}"
        shutil.copy2(src, dst)
    for cginc in ("TMPro.cginc", "TMPro_Properties.cginc", "TMPro_Surface.cginc", "TMPro_Mobile.cginc"):
        shutil.copy2(os.path.join(TMP_SHADERS, cginc), os.path.join(res_shaders, cginc))
        shutil.copy2(os.path.join(TMP_SHADERS, cginc + ".meta"), os.path.join(res_shaders, cginc + ".meta"))
    for stub in ("TMPro.asset", "TMPro_Properties.asset", "TMPro_Surface.asset"):
        for ext in ("", ".meta"):
            sp = os.path.join(res_shaders, stub + ext)
            if os.path.exists(sp):
                os.remove(sp)
    print(f"[prepare] replaced {len(TMP_SHADER_MAP)} TMP shaders + installed 4 TMPro*.cginc")

    # 6. Configure 4 SDF Atlas PNG metas for lossless Alpha8 at full resolution (4096 / 512)
    for rel_meta, max_sz in SDF_ATLASES:
        mp = os.path.join(PROJ, rel_meta)
        txt = open(mp, encoding="utf-8").read()
        txt = re.sub(r"(\n\s*textureType:\s*)\d+", r"\g<1>10", txt)
        txt = re.sub(r"(\n\s*singleChannelComponent:\s*)\d+", r"\g<1>0", txt)
        txt = re.sub(r"(\n\s*alphaUsage:\s*)\d+", r"\g<1>1", txt)
        txt = re.sub(r"(\n\s*alphaIsTransparency:\s*)\d+", r"\g<1>0", txt)
        txt = re.sub(r"(\n\s*enableMipMap:\s*)\d+", r"\g<1>0", txt)
        txt = re.sub(r"(\n\s*sRGBTexture:\s*)\d+", r"\g<1>0", txt)
        txt = re.sub(r"(\n\s*maxTextureSize:\s*)\d+", rf"\g<1>{max_sz}", txt)
        txt = re.sub(r"(\n\s*textureCompression:\s*)\d+", r"\g<1>0", txt)
        txt = re.sub(r"(\n\s*textureFormat:\s*)-?\d+", r"\g<1>1", txt)
        open(mp, "w", encoding="utf-8").write(txt)
    print("[prepare] configured 4 SDF Atlas TextureImporter metas for lossless Alpha8 (4096x4096 / 512x512)")

    # 7. Restore human-readable AudioMixer exposed parameter names (exact same CRC32s!)
    mixer_path = os.path.join(PROJ, "Assets", "Resources", "AudioMixer.mixer")
    mixer_txt = open(mixer_path, encoding="utf-8").read()
    for fake, real in [
        ("vtmqORH", "volMaster"),
        ("iOIiqpH", "volBgm"),
        ("MHTKtrN", "volSfx"),
        ("uUnOUjH", "volMovie"),
        ("hihJokL", "volVoice"),
    ]:
        mixer_txt = mixer_txt.replace(f"name: {fake}", f"name: {real}")
    open(mixer_path, "w", encoding="utf-8").write(mixer_txt)
    print("[prepare] restored AudioMixer exposed parameter names (volMaster/volBgm/volSfx/volMovie/volVoice)")

    # 7b. Provide missing dynamic Font Texture placeholder for cour_v10 (guid f2cdbf2f8eea1ba4fbd59b33031c9cd8)
    tex_dir = os.path.join(PROJ, "Assets", "Texture2D")
    src_ft = os.path.join(tex_dir, "Font Texture.texture2D")
    dst_ft = os.path.join(tex_dir, "Font Texture_cour.texture2D")
    shutil.copy2(src_ft, dst_ft)
    meta_txt = open(src_ft + ".meta", encoding="utf-8").read()
    meta_txt = re.sub(r"guid:\s*[0-9a-f]{32}", "guid: f2cdbf2f8eea1ba4fbd59b33031c9cd8", meta_txt, count=1)
    open(dst_ft + ".meta", "w", encoding="utf-8").write(meta_txt)
    print("[prepare] added Font Texture_cour.texture2D placeholder for dynamic font cour_v10")

    # 7c. Fix AssetRipper 2017->2021 RenderTexture serialization bug:
    #     AssetRipper writes serializedVersion: 5 (Unity 2021 GraphicsFormat) with Unity 2017's
    #     m_ColorFormat: 0 (RenderTextureFormat.ARGB32), which Unity 2021 reads as GraphicsFormat.None!
    rt_dir = os.path.join(PROJ, "Assets", "RenderTexture")
    if os.path.isdir(rt_dir):
        for fn in sorted(os.listdir(rt_dir)):
            if not fn.endswith(".renderTexture"):
                continue
            rtp = os.path.join(rt_dir, fn)
            rt_txt = open(rtp, encoding="utf-8").read()
            rt_txt = re.sub(r"(\n\s*m_ColorFormat:\s*)0\b", r"\g<1>8", rt_txt)
            rt_txt = re.sub(r"(\n\s*m_EnableCompatibleFormat:\s*)0\b", r"\g<1>1", rt_txt)
            rt_txt = re.sub(r"(\n\s*m_ShadowSamplingMode:\s*)0\b", r"\g<1>2", rt_txt)
            if fn in ("RenderTarget.renderTexture", "RTxbg.renderTexture"):
                rt_txt = re.sub(r"(\n\s*m_SRGB:\s*)1\b", r"\g<1>0", rt_txt)
            open(rtp, "w", encoding="utf-8").write(rt_txt)
        print("[prepare] fixed Assets/RenderTexture/*.renderTexture (m_ColorFormat=8 R8G8B8A8_UNorm)")

    # 8. Install UpgradePlayerBuild.cs Editor script
    editor_dir = os.path.join(PROJ, "Assets", "Editor")
    os.makedirs(editor_dir, exist_ok=True)
    open(os.path.join(editor_dir, "UpgradePlayerBuild.cs"), "w", encoding="utf-8").write(UPGRADE_EDITOR_CS)
    print("[prepare] installed Assets/Editor/UpgradePlayerBuild.cs")


if __name__ == "__main__":
    main()
