#!/usr/bin/env python3
"""
生成 FocusCull.xcodeproj/project.pbxproj 及共享 Scheme。
支持 Xcode 直接打开并构建 FocusCull (macOS App)、FocusCullCore (静态库)、
focuscull-tool (CLI) 和 FocusCullCoreTests (单元测试)。
"""

from __future__ import annotations

import hashlib
import os
from pathlib import Path

PROJECT_ROOT = Path(__file__).resolve().parent.parent
XCODEPROJ_DIR = PROJECT_ROOT / "FocusCull.xcodeproj"
SCHEMES_DIR = XCODEPROJ_DIR / "xcshareddata" / "xcschemes"


def stable_id(seed: str) -> str:
    """基于字符串生成稳定的 24 位大写十六进制 PBX UUID。"""
    return hashlib.sha1(seed.encode("utf-8")).hexdigest()[:24].upper()


def collect_swift_files(rel_dir: str) -> list[str]:
    base = PROJECT_ROOT / rel_dir
    if not base.exists():
        return []
    files = [
        p.relative_to(PROJECT_ROOT).as_posix()
        for p in sorted(base.rglob("*.swift"))
        if p.is_file()
    ]
    return files


def pbx_quote(value: str) -> str:
    if not value:
        return '""'
    safe = set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/")
    if all(ch in safe for ch in value):
        return value
    escaped = value.replace("\\", "\\\\").replace('"', '\\"')
    return f'"{escaped}"'


def generate_project() -> None:
    core_files = collect_swift_files("Sources/FocusCullCore")
    app_files = collect_swift_files("Sources/FocusCull")
    tool_files = collect_swift_files("Sources/FocusCullTool")
    test_files = collect_swift_files("Tests/FocusCullCoreTests")

    frameworks = [
        "Metal.framework",
        "Vision.framework",
        "ImageIO.framework",
        "AppKit.framework",
        "SwiftUI.framework",
        "UniformTypeIdentifiers.framework",
    ]

    # 固定对象 ID
    ids = {
        "project": stable_id("project:FocusCull"),
        "main_group": stable_id("group:main"),
        "products_group": stable_id("group:Products"),
        "frameworks_group": stable_id("group:Frameworks"),
        "sources_group": stable_id("group:Sources"),
        "core_group": stable_id("group:Sources/FocusCullCore"),
        "app_group": stable_id("group:Sources/FocusCull"),
        "tool_group": stable_id("group:Sources/FocusCullTool"),
        "tests_group": stable_id("group:Tests/FocusCullCoreTests"),
        "resources_group": stable_id("group:Resources"),
        # Products
        "prod_core": stable_id("product:libFocusCullCore.a"),
        "prod_app": stable_id("product:FocusCull.app"),
        "prod_tool": stable_id("product:focuscull-tool"),
        "prod_tests": stable_id("product:FocusCullCoreTests.xctest"),
        # Info.plist & Icon
        "ref_infoplist": stable_id("fileref:Info.plist"),
        "ref_appicon": stable_id("fileref:Resources/AppIcon.icns"),
        "bf_appicon": stable_id("buildfile:Resources/AppIcon.icns"),
        # Targets
        "target_core": stable_id("target:FocusCullCore"),
        "target_app": stable_id("target:FocusCull"),
        "target_tool": stable_id("target:focuscull-tool"),
        "target_tests": stable_id("target:FocusCullCoreTests"),
        # Build phases
        "phase_core_sources": stable_id("phase:core:sources"),
        "phase_core_frameworks": stable_id("phase:core:frameworks"),
        "phase_app_sources": stable_id("phase:app:sources"),
        "phase_app_frameworks": stable_id("phase:app:frameworks"),
        "phase_app_resources": stable_id("phase:app:resources"),
        "phase_tool_sources": stable_id("phase:tool:sources"),
        "phase_tool_frameworks": stable_id("phase:tool:frameworks"),
        "phase_tests_sources": stable_id("phase:tests:sources"),
        "phase_tests_frameworks": stable_id("phase:tests:frameworks"),
        # Dependencies
        "proxy_core": stable_id("proxy:FocusCullCore"),
        "dep_app_core": stable_id("dep:app:core"),
        "dep_tool_core": stable_id("dep:tool:core"),
        "dep_tests_core": stable_id("dep:tests:core"),
        # Link static lib build files
        "bf_link_core_app": stable_id("buildfile:link:core:app"),
        "bf_link_core_tool": stable_id("buildfile:link:core:tool"),
        "bf_link_core_tests": stable_id("buildfile:link:core:tests"),
        # Config lists & configs
        "cfglist_project": stable_id("cfglist:project"),
        "cfg_project_debug": stable_id("cfg:project:Debug"),
        "cfg_project_release": stable_id("cfg:project:Release"),
        "cfglist_core": stable_id("cfglist:core"),
        "cfg_core_debug": stable_id("cfg:core:Debug"),
        "cfg_core_release": stable_id("cfg:core:Release"),
        "cfglist_app": stable_id("cfglist:app"),
        "cfg_app_debug": stable_id("cfg:app:Debug"),
        "cfg_app_release": stable_id("cfg:app:Release"),
        "cfglist_tool": stable_id("cfglist:tool"),
        "cfg_tool_debug": stable_id("cfg:tool:Debug"),
        "cfg_tool_release": stable_id("cfg:tool:Release"),
        "cfglist_tests": stable_id("cfglist:tests"),
        "cfg_tests_debug": stable_id("cfg:tests:Debug"),
        "cfg_tests_release": stable_id("cfg:tests:Release"),
    }

    build_files: list[str] = []
    file_refs: list[str] = []

    def add_swift_sources(files: list[str], target_key: str) -> tuple[list[str], list[str]]:
        ref_ids: list[str] = []
        bf_ids: list[str] = []
        for rel in files:
            name = os.path.basename(rel)
            rid = stable_id(f"fileref:{rel}")
            bid = stable_id(f"buildfile:{target_key}:{rel}")
            ref_ids.append(rid)
            bf_ids.append(bid)
            file_refs.append(
                f"\t\t{rid} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; "
                f"name = {pbx_quote(name)}; path = {pbx_quote(rel)}; sourceTree = SOURCE_ROOT; }};"
            )
            build_files.append(
                f"\t\t{bid} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {rid} /* {name} */; }};"
            )
        return ref_ids, bf_ids

    core_refs, core_bfs = add_swift_sources(core_files, "core")
    app_refs, app_bfs = add_swift_sources(app_files, "app")
    tool_refs, tool_bfs = add_swift_sources(tool_files, "tool")
    test_refs, test_bfs = add_swift_sources(test_files, "tests")

    # 系统 Frameworks
    fw_refs: list[str] = []
    fw_bfs_app: list[str] = []
    fw_bfs_core: list[str] = []
    for fw in frameworks:
        rid = stable_id(f"fileref:fw:{fw}")
        bid_app = stable_id(f"buildfile:fw:app:{fw}")
        bid_core = stable_id(f"buildfile:fw:core:{fw}")
        fw_refs.append(rid)
        fw_bfs_app.append(bid_app)
        if fw in ("Metal.framework", "Vision.framework", "ImageIO.framework", "AppKit.framework", "UniformTypeIdentifiers.framework"):
            fw_bfs_core.append(bid_core)
            build_files.append(
                f"\t\t{bid_core} /* {fw} in Frameworks */ = {{isa = PBXBuildFile; fileRef = {rid} /* {fw} */; }};"
            )
        file_refs.append(
            f"\t\t{rid} /* {fw} */ = {{isa = PBXFileReference; lastKnownFileType = wrapper.framework; "
            f"name = {pbx_quote(fw)}; path = System/Library/Frameworks/{fw}; sourceTree = SDKROOT; }};"
        )
        build_files.append(
            f"\t\t{bid_app} /* {fw} in Frameworks */ = {{isa = PBXBuildFile; fileRef = {rid} /* {fw} */; }};"
        )

    # Info.plist, AppIcon.icns 与 Products
    file_refs.extend([
        f"\t\t{ids['ref_infoplist']} /* Info.plist */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = Info.plist; sourceTree = SOURCE_ROOT; }};",
        f"\t\t{ids['ref_appicon']} /* AppIcon.icns */ = {{isa = PBXFileReference; lastKnownFileType = image.icns; name = AppIcon.icns; path = Resources/AppIcon.icns; sourceTree = SOURCE_ROOT; }};",
        f"\t\t{ids['prod_core']} /* libFocusCullCore.a */ = {{isa = PBXFileReference; explicitFileType = archive.ar; includeInIndex = 0; path = libFocusCullCore.a; sourceTree = BUILT_PRODUCTS_DIR; }};",
        f"\t\t{ids['prod_app']} /* FocusCull.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = FocusCull.app; sourceTree = BUILT_PRODUCTS_DIR; }};",
        f"\t\t{ids['prod_tool']} /* focuscull-tool */ = {{isa = PBXFileReference; explicitFileType = \"compiled.mach-o.executable\"; includeInIndex = 0; path = focuscull-tool; sourceTree = BUILT_PRODUCTS_DIR; }};",
        f"\t\t{ids['prod_tests']} /* FocusCullCoreTests.xctest */ = {{isa = PBXFileReference; explicitFileType = wrapper.cfbundle; includeInIndex = 0; path = FocusCullCoreTests.xctest; sourceTree = BUILT_PRODUCTS_DIR; }};",
    ])

    build_files.extend([
        f"\t\t{ids['bf_appicon']} /* AppIcon.icns in Resources */ = {{isa = PBXBuildFile; fileRef = {ids['ref_appicon']} /* AppIcon.icns */; }};",
        f"\t\t{ids['bf_link_core_app']} /* libFocusCullCore.a in Frameworks */ = {{isa = PBXBuildFile; fileRef = {ids['prod_core']} /* libFocusCullCore.a */; }};",
        f"\t\t{ids['bf_link_core_tool']} /* libFocusCullCore.a in Frameworks */ = {{isa = PBXBuildFile; fileRef = {ids['prod_core']} /* libFocusCullCore.a */; }};",
        f"\t\t{ids['bf_link_core_tests']} /* libFocusCullCore.a in Frameworks */ = {{isa = PBXBuildFile; fileRef = {ids['prod_core']} /* libFocusCullCore.a */; }};",
    ])

    def fmt_list(items: list[str]) -> str:
        return "\n".join(f"\t\t\t\t{item}," for item in items)

    pbxproj = f"""// !$*UTF8*$!
{{
\tarchiveVersion = 1;
\tclasses = {{
\t}};
\tobjectVersion = 56;
\tobjects = {{

/* Begin PBXBuildFile section */
{chr(10).join(build_files)}
/* End PBXBuildFile section */

/* Begin PBXContainerItemProxy section */
\t\t{ids['proxy_core']} /* PBXContainerItemProxy */ = {{
\t\t\tisa = PBXContainerItemProxy;
\t\t\tcontainerPortal = {ids['project']} /* Project object */;
\t\t\tproxyType = 1;
\t\t\tremoteGlobalIDString = {ids['target_core']};
\t\t\tremoteInfo = FocusCullCore;
\t\t}};
/* End PBXContainerItemProxy section */

/* Begin PBXFileReference section */
{chr(10).join(file_refs)}
/* End PBXFileReference section */

/* Begin PBXFrameworksBuildPhase section */
\t\t{ids['phase_core_frameworks']} /* Frameworks */ = {{
\t\t\tisa = PBXFrameworksBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
{fmt_list(fw_bfs_core)}
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
\t\t{ids['phase_app_frameworks']} /* Frameworks */ = {{
\t\t\tisa = PBXFrameworksBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
\t\t\t\t{ids['bf_link_core_app']},
{fmt_list(fw_bfs_app)}
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
\t\t{ids['phase_tool_frameworks']} /* Frameworks */ = {{
\t\t\tisa = PBXFrameworksBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
\t\t\t\t{ids['bf_link_core_tool']},
{fmt_list(fw_bfs_core)}
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
\t\t{ids['phase_tests_frameworks']} /* Frameworks */ = {{
\t\t\tisa = PBXFrameworksBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
\t\t\t\t{ids['bf_link_core_tests']},
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
/* End PBXFrameworksBuildPhase section */

/* Begin PBXGroup section */
\t\t{ids['main_group']} = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
\t\t\t\t{ids['sources_group']} /* Sources */,
\t\t\t\t{ids['tests_group']} /* Tests */,
\t\t\t\t{ids['resources_group']} /* Resources */,
\t\t\t\t{ids['ref_infoplist']} /* Info.plist */,
\t\t\t\t{ids['frameworks_group']} /* Frameworks */,
\t\t\t\t{ids['products_group']} /* Products */,
\t\t\t);
\t\t\tsourceTree = "<group>";
\t\t}};
\t\t{ids['sources_group']} /* Sources */ = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
\t\t\t\t{ids['core_group']} /* FocusCullCore */,
\t\t\t\t{ids['app_group']} /* FocusCull */,
\t\t\t\t{ids['tool_group']} /* FocusCullTool */,
\t\t\t);
\t\t\tname = Sources;
\t\t\tsourceTree = "<group>";
\t\t}};
\t\t{ids['core_group']} /* FocusCullCore */ = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
{fmt_list(core_refs)}
\t\t\t);
\t\t\tname = FocusCullCore;
\t\t\tsourceTree = "<group>";
\t\t}};
\t\t{ids['app_group']} /* FocusCull */ = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
{fmt_list(app_refs)}
\t\t\t);
\t\t\tname = FocusCull;
\t\t\tsourceTree = "<group>";
\t\t}};
\t\t{ids['tool_group']} /* FocusCullTool */ = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
{fmt_list(tool_refs)}
\t\t\t);
\t\t\tname = FocusCullTool;
\t\t\tsourceTree = "<group>";
\t\t}};
\t\t{ids['tests_group']} /* Tests */ = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
{fmt_list(test_refs)}
\t\t\t);
\t\t\tname = FocusCullCoreTests;
\t\t\tsourceTree = "<group>";
\t\t}};
\t\t{ids['resources_group']} /* Resources */ = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
\t\t\t\t{ids['ref_appicon']} /* AppIcon.icns */,
\t\t\t);
\t\t\tname = Resources;
\t\t\tsourceTree = "<group>";
\t\t}};
\t\t{ids['frameworks_group']} /* Frameworks */ = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
{fmt_list(fw_refs)}
\t\t\t);
\t\t\tname = Frameworks;
\t\t\tsourceTree = "<group>";
\t\t}};
\t\t{ids['products_group']} /* Products */ = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
\t\t\t\t{ids['prod_core']} /* libFocusCullCore.a */,
\t\t\t\t{ids['prod_app']} /* FocusCull.app */,
\t\t\t\t{ids['prod_tool']} /* focuscull-tool */,
\t\t\t\t{ids['prod_tests']} /* FocusCullCoreTests.xctest */,
\t\t\t);
\t\t\tname = Products;
\t\t\tsourceTree = "<group>";
\t\t}};
/* End PBXGroup section */

/* Begin PBXNativeTarget section */
\t\t{ids['target_core']} /* FocusCullCore */ = {{
\t\t\tisa = PBXNativeTarget;
\t\t\tbuildConfigurationList = {ids['cfglist_core']};
\t\t\tbuildPhases = (
\t\t\t\t{ids['phase_core_sources']} /* Sources */,
\t\t\t\t{ids['phase_core_frameworks']} /* Frameworks */,
\t\t\t);
\t\t\tbuildRules = (
\t\t\t);
\t\t\tdependencies = (
\t\t\t);
\t\t\tname = FocusCullCore;
\t\t\tproductName = FocusCullCore;
\t\t\tproductReference = {ids['prod_core']} /* libFocusCullCore.a */;
\t\t\tproductType = "com.apple.product-type.library.static";
\t\t}};
\t\t{ids['target_app']} /* FocusCull */ = {{
\t\t\tisa = PBXNativeTarget;
\t\t\tbuildConfigurationList = {ids['cfglist_app']};
\t\t\tbuildPhases = (
\t\t\t\t{ids['phase_app_sources']} /* Sources */,
\t\t\t\t{ids['phase_app_frameworks']} /* Frameworks */,
\t\t\t\t{ids['phase_app_resources']} /* Resources */,
\t\t\t);
\t\t\tbuildRules = (
\t\t\t);
\t\t\tdependencies = (
\t\t\t\t{ids['dep_app_core']} /* PBXTargetDependency */,
\t\t\t);
\t\t\tname = FocusCull;
\t\t\tproductName = FocusCull;
\t\t\tproductReference = {ids['prod_app']} /* FocusCull.app */;
\t\t\tproductType = "com.apple.product-type.application";
\t\t}};
\t\t{ids['target_tool']} /* focuscull-tool */ = {{
\t\t\tisa = PBXNativeTarget;
\t\t\tbuildConfigurationList = {ids['cfglist_tool']};
\t\t\tbuildPhases = (
\t\t\t\t{ids['phase_tool_sources']} /* Sources */,
\t\t\t\t{ids['phase_tool_frameworks']} /* Frameworks */,
\t\t\t);
\t\t\tbuildRules = (
\t\t\t);
\t\t\tdependencies = (
\t\t\t\t{ids['dep_tool_core']} /* PBXTargetDependency */,
\t\t\t);
\t\t\tname = "focuscull-tool";
\t\t\tproductName = "focuscull-tool";
\t\t\tproductReference = {ids['prod_tool']} /* focuscull-tool */;
\t\t\tproductType = "com.apple.product-type.tool";
\t\t}};
\t\t{ids['target_tests']} /* FocusCullCoreTests */ = {{
\t\t\tisa = PBXNativeTarget;
\t\t\tbuildConfigurationList = {ids['cfglist_tests']};
\t\t\tbuildPhases = (
\t\t\t\t{ids['phase_tests_sources']} /* Sources */,
\t\t\t\t{ids['phase_tests_frameworks']} /* Frameworks */,
\t\t\t);
\t\t\tbuildRules = (
\t\t\t);
\t\t\tdependencies = (
\t\t\t\t{ids['dep_tests_core']} /* PBXTargetDependency */,
\t\t\t);
\t\t\tname = FocusCullCoreTests;
\t\t\tproductName = FocusCullCoreTests;
\t\t\tproductReference = {ids['prod_tests']} /* FocusCullCoreTests.xctest */;
\t\t\tproductType = "com.apple.product-type.bundle.unit-test";
\t\t}};
/* End PBXNativeTarget section */

/* Begin PBXProject section */
\t\t{ids['project']} /* Project object */ = {{
\t\t\tisa = PBXProject;
\t\t\tattributes = {{
\t\t\t\tBuildIndependentTargetsInParallel = 1;
\t\t\t\tLastSwiftUpdateCheck = 1600;
\t\t\t\tLastUpgradeCheck = 1600;
\t\t\t}};
\t\t\tbuildConfigurationList = {ids['cfglist_project']};
\t\t\tcompatibilityVersion = "Xcode 14.0";
\t\t\tdevelopmentRegion = "zh-Hans";
\t\t\thasScannedForEncodings = 0;
\t\t\tknownRegions = (
\t\t\t\t"zh-Hans",
\t\t\t\ten,
\t\t\t\tBase,
\t\t\t);
\t\t\tmainGroup = {ids['main_group']};
\t\t\tproductRefGroup = {ids['products_group']} /* Products */;
\t\t\tprojectDirPath = "";
\t\t\tprojectRoot = "";
\t\t\ttargets = (
\t\t\t\t{ids['target_core']} /* FocusCullCore */,
\t\t\t\t{ids['target_app']} /* FocusCull */,
\t\t\t\t{ids['target_tool']} /* focuscull-tool */,
\t\t\t\t{ids['target_tests']} /* FocusCullCoreTests */,
\t\t\t);
\t\t}};
/* End PBXProject section */

/* Begin PBXResourcesBuildPhase section */
\t\t{ids['phase_app_resources']} /* Resources */ = {{
\t\t\tisa = PBXResourcesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
\t\t\t\t{ids['bf_appicon']} /* AppIcon.icns in Resources */,
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
/* End PBXResourcesBuildPhase section */

/* Begin PBXSourcesBuildPhase section */
\t\t{ids['phase_core_sources']} /* Sources */ = {{
\t\t\tisa = PBXSourcesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
{fmt_list(core_bfs)}
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
\t\t{ids['phase_app_sources']} /* Sources */ = {{
\t\t\tisa = PBXSourcesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
{fmt_list(app_bfs)}
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
\t\t{ids['phase_tool_sources']} /* Sources */ = {{
\t\t\tisa = PBXSourcesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
{fmt_list(tool_bfs)}
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
\t\t{ids['phase_tests_sources']} /* Sources */ = {{
\t\t\tisa = PBXSourcesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
{fmt_list(test_bfs)}
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
/* End PBXSourcesBuildPhase section */

/* Begin PBXTargetDependency section */
\t\t{ids['dep_app_core']} /* PBXTargetDependency */ = {{
\t\t\tisa = PBXTargetDependency;
\t\t\ttarget = {ids['target_core']} /* FocusCullCore */;
\t\t\ttargetProxy = {ids['proxy_core']} /* PBXContainerItemProxy */;
\t\t}};
\t\t{ids['dep_tool_core']} /* PBXTargetDependency */ = {{
\t\t\tisa = PBXTargetDependency;
\t\t\ttarget = {ids['target_core']} /* FocusCullCore */;
\t\t\ttargetProxy = {ids['proxy_core']} /* PBXContainerItemProxy */;
\t\t}};
\t\t{ids['dep_tests_core']} /* PBXTargetDependency */ = {{
\t\t\tisa = PBXTargetDependency;
\t\t\ttarget = {ids['target_core']} /* FocusCullCore */;
\t\t\ttargetProxy = {ids['proxy_core']} /* PBXContainerItemProxy */;
\t\t}};
/* End PBXTargetDependency section */

/* Begin XCBuildConfiguration section */
\t\t{ids['cfg_project_debug']} /* Debug */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tALWAYS_SEARCH_USER_PATHS = NO;
\t\t\t\tARCHS = "arm64 x86_64";
\t\t\t\tCLANG_ENABLE_MODULES = YES;
\t\t\t\tCODE_SIGN_IDENTITY = "-";
\t\t\t\tCODE_SIGN_STYLE = Manual;
\t\t\t\tENABLE_TESTABILITY = YES;
\t\t\t\tGCC_OPTIMIZATION_LEVEL = 0;
\t\t\t\tMACOSX_DEPLOYMENT_TARGET = 14.0;
\t\t\t\tONLY_ACTIVE_ARCH = YES;
\t\t\t\tSDKROOT = macosx;
\t\t\t\tSWIFT_ACTIVE_COMPILATION_CONDITIONS = DEBUG;
\t\t\t\tSWIFT_OPTIMIZATION_LEVEL = "-Onone";
\t\t\t\tSWIFT_VERSION = 5.0;
\t\t\t}};
\t\t\tname = Debug;
\t\t}};
\t\t{ids['cfg_project_release']} /* Release */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tALWAYS_SEARCH_USER_PATHS = NO;
\t\t\t\tARCHS = "arm64 x86_64";
\t\t\t\tCLANG_ENABLE_MODULES = YES;
\t\t\t\tCODE_SIGN_IDENTITY = "-";
\t\t\t\tCODE_SIGN_STYLE = Manual;
\t\t\t\tMACOSX_DEPLOYMENT_TARGET = 14.0;
\t\t\t\tONLY_ACTIVE_ARCH = NO;
\t\t\t\tSDKROOT = macosx;
\t\t\t\tSWIFT_COMPILATION_MODE = wholemodule;
\t\t\t\tSWIFT_OPTIMIZATION_LEVEL = "-O";
\t\t\t\tSWIFT_VERSION = 5.0;
\t\t\t}};
\t\t\tname = Release;
\t\t}};
\t\t{ids['cfg_core_debug']} /* Debug */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tDEFINES_MODULE = YES;
\t\t\t\tPRODUCT_MODULE_NAME = FocusCullCore;
\t\t\t\tPRODUCT_NAME = "$(TARGET_NAME)";
\t\t\t\tSKIP_INSTALL = YES;
\t\t\t}};
\t\t\tname = Debug;
\t\t}};
\t\t{ids['cfg_core_release']} /* Release */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tDEFINES_MODULE = YES;
\t\t\t\tPRODUCT_MODULE_NAME = FocusCullCore;
\t\t\t\tPRODUCT_NAME = "$(TARGET_NAME)";
\t\t\t\tSKIP_INSTALL = YES;
\t\t\t}};
\t\t\tname = Release;
\t\t}};
\t\t{ids['cfg_app_debug']} /* Debug */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tASSETCATALOG_COMPILER_APPICON_NAME = "";
\t\t\t\tCOMBINE_HIDPI_IMAGES = YES;
\t\t\t\tCURRENT_PROJECT_VERSION = 160;
\t\t\t\tENABLE_HARDENED_RUNTIME = NO;
\t\t\t\tGENERATE_INFOPLIST_FILE = NO;
\t\t\t\tINFOPLIST_FILE = Info.plist;
\t\t\t\tLD_RUNPATH_SEARCH_PATHS = "$(inherited) @executable_path/../Frameworks";
\t\t\t\tMARKETING_VERSION = 1.6.0;
\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = com.lee.focuscull;
\t\t\t\tPRODUCT_NAME = "$(TARGET_NAME)";
\t\t\t}};
\t\t\tname = Debug;
\t\t}};
\t\t{ids['cfg_app_release']} /* Release */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tASSETCATALOG_COMPILER_APPICON_NAME = "";
\t\t\t\tCOMBINE_HIDPI_IMAGES = YES;
\t\t\t\tCURRENT_PROJECT_VERSION = 160;
\t\t\t\tENABLE_HARDENED_RUNTIME = NO;
\t\t\t\tGENERATE_INFOPLIST_FILE = NO;
\t\t\t\tINFOPLIST_FILE = Info.plist;
\t\t\t\tLD_RUNPATH_SEARCH_PATHS = "$(inherited) @executable_path/../Frameworks";
\t\t\t\tMARKETING_VERSION = 1.6.0;
\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = com.lee.focuscull;
\t\t\t\tPRODUCT_NAME = "$(TARGET_NAME)";
\t\t\t}};
\t\t\tname = Release;
\t\t}};
\t\t{ids['cfg_tool_debug']} /* Debug */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tPRODUCT_NAME = "focuscull-tool";
\t\t\t}};
\t\t\tname = Debug;
\t\t}};
\t\t{ids['cfg_tool_release']} /* Release */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tPRODUCT_NAME = "focuscull-tool";
\t\t\t}};
\t\t\tname = Release;
\t\t}};
\t\t{ids['cfg_tests_debug']} /* Debug */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tGENERATE_INFOPLIST_FILE = YES;
\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = com.lee.focuscull.tests;
\t\t\t\tPRODUCT_NAME = "$(TARGET_NAME)";
\t\t\t}};
\t\t\tname = Debug;
\t\t}};
\t\t{ids['cfg_tests_release']} /* Release */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tGENERATE_INFOPLIST_FILE = YES;
\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = com.lee.focuscull.tests;
\t\t\t\tPRODUCT_NAME = "$(TARGET_NAME)";
\t\t\t}};
\t\t\tname = Release;
\t\t}};
/* End XCBuildConfiguration section */

/* Begin XCConfigurationList section */
\t\t{ids['cfglist_project']} /* Build configuration list for PBXProject "FocusCull" */ = {{
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (
\t\t\t\t{ids['cfg_project_debug']} /* Debug */,
\t\t\t\t{ids['cfg_project_release']} /* Release */,
\t\t\t);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t}};
\t\t{ids['cfglist_core']} /* Build configuration list for PBXNativeTarget "FocusCullCore" */ = {{
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (
\t\t\t\t{ids['cfg_core_debug']} /* Debug */,
\t\t\t\t{ids['cfg_core_release']} /* Release */,
\t\t\t);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t}};
\t\t{ids['cfglist_app']} /* Build configuration list for PBXNativeTarget "FocusCull" */ = {{
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (
\t\t\t\t{ids['cfg_app_debug']} /* Debug */,
\t\t\t\t{ids['cfg_app_release']} /* Release */,
\t\t\t);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t}};
\t\t{ids['cfglist_tool']} /* Build configuration list for PBXNativeTarget "focuscull-tool" */ = {{
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (
\t\t\t\t{ids['cfg_tool_debug']} /* Debug */,
\t\t\t\t{ids['cfg_tool_release']} /* Release */,
\t\t\t);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t}};
\t\t{ids['cfglist_tests']} /* Build configuration list for PBXNativeTarget "FocusCullCoreTests" */ = {{
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (
\t\t\t\t{ids['cfg_tests_debug']} /* Debug */,
\t\t\t\t{ids['cfg_tests_release']} /* Release */,
\t\t\t);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t}};
/* End XCConfigurationList section */
\t}};
\trootObject = {ids['project']} /* Project object */;
}}
"""

    XCODEPROJ_DIR.mkdir(parents=True, exist_ok=True)
    SCHEMES_DIR.mkdir(parents=True, exist_ok=True)

    pbx_path = XCODEPROJ_DIR / "project.pbxproj"
    pbx_path.write_text(pbxproj, encoding="utf-8")

    scheme_xml = f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme
   LastUpgradeVersion = "1600"
   version = "1.7">
   <BuildAction
      parallelizeBuildables = "YES"
      buildImplicitDependencies = "YES">
      <BuildActionEntries>
         <BuildActionEntry
            buildForTesting = "YES"
            buildForRunning = "YES"
            buildForProfiling = "YES"
            buildForArchiving = "YES"
            buildForAnalyzing = "YES">
            <BuildableReference
               BuildableIdentifier = "primary"
               BlueprintIdentifier = "{ids['target_app']}"
               BuildableName = "FocusCull.app"
               BlueprintName = "FocusCull"
               ReferencedContainer = "container:FocusCull.xcodeproj">
            </BuildableReference>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <TestAction
      buildConfiguration = "Debug"
      selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB"
      selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB"
      shouldUseLaunchSchemeArgsEnv = "YES">
      <Testables>
         <TestableReference
            skipped = "NO">
            <BuildableReference
               BuildableIdentifier = "primary"
               BlueprintIdentifier = "{ids['target_tests']}"
               BuildableName = "FocusCullCoreTests.xctest"
               BlueprintName = "FocusCullCoreTests"
               ReferencedContainer = "container:FocusCull.xcodeproj">
            </BuildableReference>
         </TestableReference>
      </Testables>
   </TestAction>
   <LaunchAction
      buildConfiguration = "Debug"
      selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB"
      selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB"
      launchStyle = "0"
      useCustomWorkingDirectory = "NO"
      ignoresPersistentStateOnLaunch = "NO"
      debugDocumentVersioning = "YES"
      debugServiceExtension = "internal"
      allowLocationSimulation = "YES">
      <BuildableProductRunnable
         runnableDebuggingMode = "0">
         <BuildableReference
            BuildableIdentifier = "primary"
            BlueprintIdentifier = "{ids['target_app']}"
            BuildableName = "FocusCull.app"
            BlueprintName = "FocusCull"
            ReferencedContainer = "container:FocusCull.xcodeproj">
         </BuildableReference>
      </BuildableProductRunnable>
   </LaunchAction>
   <ArchiveAction
      buildConfiguration = "Release"
      revealArchiveInOrganizer = "YES">
   </ArchiveAction>
</Scheme>
"""
    (SCHEMES_DIR / "FocusCull.xcscheme").write_text(scheme_xml, encoding="utf-8")

    print(f"已生成 Xcode 工程：{pbx_path}")
    print(f"  - FocusCullCore: {len(core_files)} 个源文件")
    print(f"  - FocusCull: {len(app_files)} 个源文件")
    print(f"  - focuscull-tool: {len(tool_files)} 个源文件")
    print(f"  - FocusCullCoreTests: {len(test_files)} 个源文件")


if __name__ == "__main__":
    generate_project()
