#!/usr/bin/env python3
"""Generate an Xcode project (AdSlayer.xcodeproj) for the AdSlayer Swift package layout.

Run from the repo root:  python3 scripts/gen_project.py
Requires: none (pure stdlib). Output: AdSlayer.xcodeproj/project.pbxproj
"""
import os, hashlib, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APP_DIR = os.path.join(ROOT, "Sources", "AdSlayer")
CORE_DIR = os.path.join(ROOT, "Sources", "AdSlayerCore")

def swift_files(d):
    return sorted(f for f in os.listdir(d) if f.endswith(".swift"))

APP_FILES = swift_files(APP_DIR)
CORE_FILES = swift_files(CORE_DIR)

def oid(seed):
    h = hashlib.md5(seed.encode()).hexdigest().upper()
    return h[:24]

def ref(name):
    return oid("ref:" + name)

def build_file(name):
    return oid("build:" + name)

def file_ref_path(name, sub):
    return f'{name} /* {name} */'

# ---- Object IDs ----
PROJECT = oid("project")
MAIN_GROUP = oid("maingroup")
PRODUCTS_GROUP = oid("productsgroup")
APP_GROUP = oid("appgroup")
CORE_GROUP = oid("coregroup")
CONFIG_GROUP = oid("configgroup")

TARGET_APP = oid("target:app")
TARGET_CORE = oid("target:core")

APP_PRODUCT = oid("product:app")
CORE_PRODUCT = oid("product:core")

SOURCES_PHASE_APP = oid("sourcesphase:app")
RESOURCES_PHASE_APP = oid("resourcesphase:app")
SOURCES_PHASE_CORE = oid("sourcesphase:core")
FRAMEWORKS_PHASE_APP = oid("frameworksphase:app")
EMBED_PHASE_APP = oid("embedphase:app")

# Link + embed the AdSlayerCore.framework into the app bundle
ASSETS_REF = oid("ref:assets")
BUILD_FILE_ASSETS = oid("build:assets")
BUILD_FILE_LINK_CORE = oid("build:link:core")
BUILD_FILE_EMBED_CORE = oid("build:embed:core")

PROJ_CONFIGLIST = oid("projconfiglist")
TARGET_CONFIGLIST_APP = oid("targetconfiglist:app")
TARGET_CONFIGLIST_CORE = oid("targetconfiglist:core")

PROJ_DEBUG = oid("projdebug")
PROJ_RELEASE = oid("projrelease")
APP_DEBUG = oid("appdebug")
APP_RELEASE = oid("apprelease")
CORE_DEBUG = oid("coredebug")
CORE_RELEASE = oid("corerelease")

DEP_APP_CORE = oid("dep:app:core")
CONTAINER_PROXY_APP_CORE = oid("proxy:app:core")

# ---- PBXFileReference ----
file_refs = []
for f in APP_FILES:
    file_refs.append(f'''\t\t{ref(f)} /* {f} */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; name = "{f}"; path = "{f}"; sourceTree = "<group>"; }};''')
for f in CORE_FILES:
    file_refs.append(f'''\t\t{ref("core:" + f)} /* {f} */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; name = "{f}"; path = "{f}"; sourceTree = "<group>"; }};''')
file_refs.append(f'''\t\t{ASSETS_REF} /* Assets.xcassets */ = {{isa = PBXFileReference; lastKnownFileType = folder.assetcatalog; path = Assets.xcassets; sourceTree = "<group>"; }};''')
file_refs.append(f'''\t\t{APP_PRODUCT} /* AdSlayer.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = AdSlayer.app; sourceTree = BUILT_PRODUCTS_DIR; }};''')
file_refs.append(f'''\t\t{CORE_PRODUCT} /* AdSlayerCore.framework */ = {{isa = PBXFileReference; explicitFileType = wrapper.framework; includeInIndex = 0; path = AdSlayerCore.framework; sourceTree = BUILT_PRODUCTS_DIR; }};''')

# ---- PBXBuildFile ----
build_files = []
for f in APP_FILES:
    build_files.append(f'''\t\t{build_file("app:" + f)} /* {f} in Sources */ = {{isa = PBXBuildFile; fileRef = {ref(f)} /* {f} */; }};''')
for f in CORE_FILES:
    build_files.append(f'''\t\t{build_file("core:" + f)} /* {f} in Sources */ = {{isa = PBXBuildFile; fileRef = {ref("core:" + f)} /* {f} */; }};''')

build_files.append(f'''\t\t{BUILD_FILE_ASSETS} /* Assets.xcassets in Resources */ = {{isa = PBXBuildFile; fileRef = {ASSETS_REF} /* Assets.xcassets */; }};''')
build_files.append(f'''\t\t{BUILD_FILE_LINK_CORE} /* AdSlayerCore.framework in Frameworks */ = {{isa = PBXBuildFile; fileRef = {CORE_PRODUCT} /* AdSlayerCore.framework */; }};''')
build_files.append(f'''\t\t{BUILD_FILE_EMBED_CORE} /* AdSlayerCore.framework in Embed Frameworks */ = {{isa = PBXBuildFile; fileRef = {CORE_PRODUCT} /* AdSlayerCore.framework */; settings = {{ATTRIBUTES = (CodeSignOnCopy, RemoveHeadersOnCopy, ); }}; }};''')

app_source_refs = "\n".join(f'\t\t\t\t{build_file("app:" + f)} /* {f} in Sources */,' for f in APP_FILES)
core_source_refs = "\n".join(f'\t\t\t\t{build_file("core:" + f)} /* {f} in Sources */,' for f in CORE_FILES)

app_file_refs = f'\t\t\t\t{ASSETS_REF} /* Assets.xcassets */,\n' + "\n".join(f'\t\t\t\t{ref(f)} /* {f} */,' for f in APP_FILES)
core_file_refs = "\n".join(f'\t\t\t\t{ref("core:" + f)} /* {f} */,' for f in CORE_FILES)

TESTS_DIR = os.path.join(ROOT, "Tests")

sect_file_refs = "\n".join(file_refs)
sect_build_files = "\n".join(build_files)

pbx = f'''// !$*UTF8*$!
{{
\tarchiveVersion = 1;
\tclasses = {{}};
\tobjectVersion = 56;
\tobjects = {{

/* Begin PBXBuildFile section */
{sect_build_files}
/* End PBXBuildFile section */

/* Begin PBXContainerItemProxy section */
\t\t{CONTAINER_PROXY_APP_CORE} /* PBXContainerItemProxy */ = {{
\t\t\tisa = PBXContainerItemProxy;
\t\t\tcontainerPortal = {PROJECT} /* Project object */;
\t\t\tproxyType = 1;
\t\t\tremoteGlobalIDString = {TARGET_CORE};
\t\t\tremoteInfo = AdSlayerCore;
\t\t}};
/* End PBXContainerItemProxy section */

/* Begin PBXFileReference section */
{sect_file_refs}
/* End PBXFileReference section */

/* Begin PBXFrameworksBuildPhase section */
\t\t{FRAMEWORKS_PHASE_APP} /* Frameworks */ = {{
\t\t\tisa = PBXFrameworksBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
\t\t\t\t{BUILD_FILE_LINK_CORE} /* AdSlayerCore.framework in Frameworks */,
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
/* End PBXFrameworksBuildPhase section */

/* Begin PBXCopyFilesBuildPhase section */
\t\t{EMBED_PHASE_APP} /* Embed Frameworks */ = {{
\t\t\tisa = PBXCopyFilesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tdstPath = "";
\t\t\tdstSubfolderSpec = 10;
\t\t\tfiles = (
\t\t\t\t{BUILD_FILE_EMBED_CORE} /* AdSlayerCore.framework in Embed Frameworks */,
\t\t\t);
\t\t\tname = "Embed Frameworks";
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
/* End PBXCopyFilesBuildPhase section */

/* Begin PBXGroup section */
\t\t{MAIN_GROUP} = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
\t\t\t\t{APP_GROUP} /* AdSlayer */,
\t\t\t\t{CORE_GROUP} /* AdSlayerCore */,
\t\t\t\t{PRODUCTS_GROUP} /* Products */,
\t\t\t);
\t\t\tsourceTree = "<group>";
\t\t}};
\t\t{APP_GROUP} /* AdSlayer */ = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
{app_file_refs}
\t\t\t);
\t\t\tpath = Sources/AdSlayer;
\t\t\tsourceTree = "<group>";
\t\t}};
\t\t{CORE_GROUP} /* AdSlayerCore */ = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
{core_file_refs}
\t\t\t);
\t\t\tpath = Sources/AdSlayerCore;
\t\t\tsourceTree = "<group>";
\t\t}};
\t\t{PRODUCTS_GROUP} /* Products */ = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
\t\t\t\t{APP_PRODUCT} /* AdSlayer.app */,
\t\t\t\t{CORE_PRODUCT} /* AdSlayerCore.framework */,
\t\t\t);
\t\t\tname = Products;
\t\t\tsourceTree = "<group>";
\t\t}};
/* End PBXGroup section */

/* Begin PBXNativeTarget section */
\t\t{TARGET_APP} /* AdSlayer */ = {{
\t\t\tisa = PBXNativeTarget;
\t\t\tbuildConfigurationList = {TARGET_CONFIGLIST_APP} /* Build configuration list for PBXNativeTarget "AdSlayer" */;
\t\t\tbuildPhases = (
\t\t\t\t{SOURCES_PHASE_APP} /* Sources */,
\t\t\t\t{FRAMEWORKS_PHASE_APP} /* Frameworks */,
\t\t\t\t{RESOURCES_PHASE_APP} /* Resources */,
\t\t\t\t{EMBED_PHASE_APP} /* Embed Frameworks */,
\t\t\t);
\t\t\tbuildRules = (
\t\t\t);
\t\t\tdependencies = (
\t\t\t\t{DEP_APP_CORE} /* PBXTargetDependency */,
\t\t\t);
\t\t\tname = AdSlayer;
\t\t\tproductName = AdSlayer;
\t\t\tproductReference = {APP_PRODUCT} /* AdSlayer.app */;
\t\t\tproductType = "com.apple.product-type.application";
\t\t}};
\t\t{TARGET_CORE} /* AdSlayerCore */ = {{
\t\t\tisa = PBXNativeTarget;
\t\t\tbuildConfigurationList = {TARGET_CONFIGLIST_CORE} /* Build configuration list for PBXNativeTarget "AdSlayerCore" */;
\t\t\tbuildPhases = (
\t\t\t\t{SOURCES_PHASE_CORE} /* Sources */,
\t\t\t);
\t\t\tbuildRules = (
\t\t\t);
\t\t\tdependencies = (
\t\t\t);
\t\t\tname = AdSlayerCore;
\t\t\tproductName = AdSlayerCore;
\t\t\tproductReference = {CORE_PRODUCT} /* AdSlayerCore.framework */;
\t\t\tproductType = "com.apple.product-type.framework";
\t\t}};
/* End PBXNativeTarget section */

/* Begin PBXProject section */
\t\t{PROJECT} /* Project object */ = {{
\t\t\tisa = PBXProject;
\t\t\tattributes = {{
\t\t\t\tLastSwiftUpdateCheck = 1600;
\t\t\t\tLastUpgradeCheck = 1600;
\t\t\t\tTargetAttributes = {{
\t\t\t\t\t{TARGET_APP} = {{
\t\t\t\t\t\tCreatedOnToolsVersion = 16.0;
\t\t\t\t\t\tProvisioningStyle = Automatic;
\t\t\t\t\t}};
\t\t\t\t}};
\t\t\t}};
\t\t\tbuildConfigurationList = {PROJ_CONFIGLIST} /* Build configuration list for PBXProject "AdSlayer" */;
\t\t\tcompatibilityVersion = "Xcode 14.0";
\t\t\tdevelopmentRegion = en;
\t\t\thasScannedForEncodings = 0;
\t\t\tknownRegions = (
\t\t\t\ten,
\t\t\t\tBase,
\t\t\t);
\t\t\tmainGroup = {MAIN_GROUP};
\t\t\tproductRefGroup = {PRODUCTS_GROUP} /* Products */;
\t\t\tprojectDirPath = "";
\t\t\tprojectRoot = "";
\t\t\ttargets = (
\t\t\t\t{TARGET_APP} /* AdSlayer */,
\t\t\t\t{TARGET_CORE} /* AdSlayerCore */,
\t\t\t);
\t\t}};
/* End PBXProject section */

/* Begin PBXResourcesBuildPhase section */
\t\t{RESOURCES_PHASE_APP} /* Resources */ = {{
\t\t\tisa = PBXResourcesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
\t\t\t\t{BUILD_FILE_ASSETS} /* Assets.xcassets in Resources */,
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
/* End PBXResourcesBuildPhase section */

/* Begin PBXSourcesBuildPhase section */
\t\t{SOURCES_PHASE_APP} /* Sources */ = {{
\t\t\tisa = PBXSourcesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
{app_source_refs}
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
\t\t{SOURCES_PHASE_CORE} /* Sources */ = {{
\t\t\tisa = PBXSourcesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
{core_source_refs}
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
/* End PBXSourcesBuildPhase section */

/* Begin PBXTargetDependency section */
\t\t{DEP_APP_CORE} /* PBXTargetDependency */ = {{
\t\t\tisa = PBXTargetDependency;
\t\t\ttarget = {TARGET_CORE} /* AdSlayerCore */;
\t\t\ttargetProxy = {CONTAINER_PROXY_APP_CORE} /* PBXContainerItemProxy */;
\t\t}};
/* End PBXTargetDependency section */

/* Begin XCBuildConfiguration section */
\t\t{PROJ_DEBUG} /* Debug */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tALWAYS_SEARCH_USER_PATHS = NO;
\t\t\t\tCLANG_ENABLE_MODULES = YES;
\t\t\t\tCODE_SIGN_STYLE = Automatic;
\t\t\t\tDEVELOPMENT_TEAM = "";
\t\t\t\tIPHONEOS_DEPLOYMENT_TARGET = 16.0;
\t\t\t\tONLY_ACTIVE_ARCH = YES;
\t\t\t\tSWIFT_STRICT_CONCURRENCY = complete;
\t\t\t\tSDKROOT = iphoneos;
\t\t\t\tSWIFT_VERSION = 5.0;
\t\t\t\tTARGETED_DEVICE_FAMILY = "1,2";
\t\t\t}};
\t\t\tname = Debug;
\t\t}};
\t\t{PROJ_RELEASE} /* Release */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tALWAYS_SEARCH_USER_PATHS = NO;
\t\t\t\tCLANG_ENABLE_MODULES = YES;
\t\t\t\tCODE_SIGN_STYLE = Automatic;
\t\t\t\tDEVELOPMENT_TEAM = "";
\t\t\t\tIPHONEOS_DEPLOYMENT_TARGET = 16.0;
\t\t\t\tSDKROOT = iphoneos;
\t\t\t\tSWIFT_STRICT_CONCURRENCY = complete;
\t\t\t\tSWIFT_VERSION = 5.0;
\t\t\t\tTARGETED_DEVICE_FAMILY = "1,2";
\t\t\t}};
\t\t\tname = Release;
\t\t}};
\t\t{APP_DEBUG} /* Debug */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;\n\t\t\t\tCURRENT_PROJECT_VERSION = 1;\n\t\t\t\tMARKETING_VERSION = 0.2.9;\n\t\t\t\tCODE_SIGN_ENTITLEMENTS = Config/AdSlayer.entitlements;
\t\t\t\tGENERATE_INFOPLIST_FILE = NO;
\t\t\t\tINFOPLIST_FILE = Config/Info.plist;
\t\t\t\tLD_RUNPATH_SEARCH_PATHS = (
\t\t\t\t\t"$(inherited)",
\t\t\t\t\t"@executable_path/Frameworks",
\t\t\t\t);
\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = com.adslayer.app;
\t\t\t\tPRODUCT_NAME = AdSlayer;
\t\t\t\tSWIFT_VERSION = 5.0;
\t\t\t\tTARGETED_DEVICE_FAMILY = "1,2";
\t\t\t}};
\t\t\tname = Debug;
\t\t}};
\t\t{APP_RELEASE} /* Release */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;\n\t\t\t\tCURRENT_PROJECT_VERSION = 1;\n\t\t\t\tMARKETING_VERSION = 0.2.9;\n\t\t\t\tCODE_SIGN_ENTITLEMENTS = Config/AdSlayer.entitlements;
\t\t\t\tGENERATE_INFOPLIST_FILE = NO;
\t\t\t\tINFOPLIST_FILE = Config/Info.plist;
\t\t\t\tLD_RUNPATH_SEARCH_PATHS = (
\t\t\t\t\t"$(inherited)",
\t\t\t\t\t"@executable_path/Frameworks",
\t\t\t\t);
\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = com.adslayer.app;
\t\t\t\tPRODUCT_NAME = AdSlayer;
\t\t\t\tSWIFT_VERSION = 5.0;
\t\t\t\tTARGETED_DEVICE_FAMILY = "1,2";
\t\t\t}};
\t\t\tname = Release;
\t\t}};
\t\t{CORE_DEBUG} /* Debug */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tCURRENT_PROJECT_VERSION = 1;
\t\t\t\tDEFINES_MODULE = YES;
\t\t\t\tDYLIB_INSTALL_NAME_BASE = "@rpath";
\t\t\t\tGENERATE_INFOPLIST_FILE = YES;
\t\t\t\tMARKETING_VERSION = 0.2.9;
\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = com.adslayer.core;
\t\t\t\tPRODUCT_NAME = AdSlayerCore;
\t\t\t\tSKIP_INSTALL = YES;
\t\t\t\tSWIFT_VERSION = 5.0;
\t\t\t}};
\t\t\tname = Debug;
\t\t}};
\t\t{CORE_RELEASE} /* Release */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tCURRENT_PROJECT_VERSION = 1;
\t\t\t\tDEFINES_MODULE = YES;
\t\t\t\tDYLIB_INSTALL_NAME_BASE = "@rpath";
\t\t\t\tGENERATE_INFOPLIST_FILE = YES;
\t\t\t\tMARKETING_VERSION = 0.2.9;
\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = com.adslayer.core;
\t\t\t\tPRODUCT_NAME = AdSlayerCore;
\t\t\t\tSKIP_INSTALL = YES;
\t\t\t\tSWIFT_VERSION = 5.0;
\t\t\t}};
\t\t\tname = Release;
\t\t}};
/* End XCBuildConfiguration section */

/* Begin XCConfigurationList section */
\t\t{PROJ_CONFIGLIST} /* Build configuration list for PBXProject "AdSlayer" */ = {{
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (
\t\t\t\t{PROJ_DEBUG} /* Debug */,
\t\t\t\t{PROJ_RELEASE} /* Release */,
\t\t\t);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t}};
\t\t{TARGET_CONFIGLIST_APP} /* Build configuration list for PBXNativeTarget "AdSlayer" */ = {{
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (
\t\t\t\t{APP_DEBUG} /* Debug */,
\t\t\t\t{APP_RELEASE} /* Release */,
\t\t\t);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t}};
\t\t{TARGET_CONFIGLIST_CORE} /* Build configuration list for PBXNativeTarget "AdSlayerCore" */ = {{
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (
\t\t\t\t{CORE_DEBUG} /* Debug */,
\t\t\t\t{CORE_RELEASE} /* Release */,
\t\t\t);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t}};
/* End XCConfigurationList section */
\t}};
\trootObject = {PROJECT} /* Project object */;
}}
'''

out_dir = os.path.join(ROOT, "AdSlayer.xcodeproj")
os.makedirs(out_dir, exist_ok=True)
with open(os.path.join(out_dir, "project.pbxproj"), "w") as f:
    f.write(pbx)

# simple shared scheme
scheme_dir = os.path.join(out_dir, "xcshareddata", "xcschemes")
os.makedirs(scheme_dir, exist_ok=True)
scheme = f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion = "1600" version = "1.7">
   <BuildAction parallelizeBuildables = "YES" buildImplicitDependencies = "YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting = "YES" buildForRunning = "YES" buildForProfiling = "YES" buildForArchiving = "YES" buildForAnalyzing = "YES">
            <BuildableReference BuildableIdentifier = "primary" BlueprintIdentifier = "{TARGET_APP}" BuildableName = "AdSlayer.app" BlueprintName = "AdSlayer" ReferencedContainer = "container:AdSlayer.xcodeproj"/>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <LaunchAction buildConfiguration = "Debug" selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle = "0" useCustomWorkingDirectory = "NO" ignoresPersistentStateOnLaunch = "NO" debugDocumentVersioning = "YES" debugServiceExtension = "internal" allowLocationSimulation = "YES">
      <BuildableProductRunnable runnableDebuggingMode = "0">
         <BuildableReference BuildableIdentifier = "primary" BlueprintIdentifier = "{TARGET_APP}" BuildableName = "AdSlayer.app" BlueprintName = "AdSlayer" ReferencedContainer = "container:AdSlayer.xcodeproj"/>
      </BuildableProductRunnable>
   </LaunchAction>
   <ProfileAction buildConfiguration = "Release" shouldUseLaunchSchemeArgsEnv = "YES" savedToolIdentifier = "" useCustomWorkingDirectory = "NO" debugDocumentVersioning = "YES">
      <BuildableProductRunnable runnableDebuggingMode = "0">
         <BuildableReference BuildableIdentifier = "primary" BlueprintIdentifier = "{TARGET_APP}" BuildableName = "AdSlayer.app" BlueprintName = "AdSlayer" ReferencedContainer = "container:AdSlayer.xcodeproj"/>
      </BuildableProductRunnable>
   </ProfileAction>
   <AnalyzeAction buildConfiguration = "Debug"/>
   <ArchiveAction buildConfiguration = "Release" revealArchiveInOrganizer = "YES"/>
</Scheme>
'''
with open(os.path.join(scheme_dir, "AdSlayer.xcscheme"), "w") as f:
    f.write(scheme)

print("generated", out_dir)
