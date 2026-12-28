#!/usr/bin/env bash
set -euo pipefail

# Generates mobile/Buddies.xcodeproj deterministically.
# Uses `xcodegen` when installed and App/ sources exist; otherwise falls back
# to the embedded Python 3 generator that emits an Xcode 26-compatible project
# and shared scheme with zero external dependencies.

MOBILE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FORCE_PYTHON=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --python)
      FORCE_PYTHON=1
      shift
      ;;
    -h|--help)
      cat <<'EOF'
Usage: generate-xcodeproj.sh [--python]

Generates mobile/Buddies.xcodeproj for the multiplatform (iOS 18+ / macOS 15+)
SwiftUI Buddies app linked against the local BuddiesMobile SwiftPM package.

Options:
  --python   Bypass xcodegen and use the embedded deterministic Python 3 generator.
  -h, --help Show this help text.
EOF
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

if [[ "$FORCE_PYTHON" -eq 0 ]] && command -v xcodegen >/dev/null 2>&1 && [[ -f "$MOBILE_DIR/App/BuddiesApp.swift" ]]; then
  echo "[generate-xcodeproj] Using xcodegen ($(xcodegen --version))"
  (cd "$MOBILE_DIR" && xcodegen generate --spec project.yml)
  echo "[generate-xcodeproj] Generated $MOBILE_DIR/Buddies.xcodeproj"
  exit 0
fi

if [[ "$FORCE_PYTHON" -eq 0 ]] && command -v xcodegen >/dev/null 2>&1 && [[ ! -f "$MOBILE_DIR/App/BuddiesApp.swift" ]]; then
  echo "[generate-xcodeproj] App/BuddiesApp.swift not present yet; using embedded Python 3 generator"
else
  echo "[generate-xcodeproj] Using embedded Python 3 generator"
fi

python3 - "$MOBILE_DIR" <<'PYEOF'
import hashlib
import os
import re
import sys
from pathlib import Path

mobile_dir = Path(sys.argv[1]).resolve()
xcodeproj_dir = mobile_dir / "Buddies.xcodeproj"
schemes_dir = xcodeproj_dir / "xcshareddata" / "xcschemes"
app_dir = mobile_dir / "App"

PRODUCT_NAME = "Buddies"
BUNDLE_ID = "sh.buddies.mobile"
LOCAL_PACKAGE_PRODUCTS = ["BuddiesWire", "BuddiesCore", "BuddiesVoice", "BuddiesUI"]

SAFE_UNQUOTED = re.compile(r"^[A-Za-z0-9._/]+$")


def oid(key: str) -> str:
    """Return a deterministic 24-character uppercase hex PBX object identifier."""
    return hashlib.sha256(f"buddies-mobile-pbx:{key}".encode("utf-8")).hexdigest()[:24].upper()


def q(value: str) -> str:
    """Format a scalar string for OpenStep plist output."""
    if value and SAFE_UNQUOTED.match(value):
        return value
    escaped = (
        value.replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("\n", "\\n")
        .replace("\t", "\\t")
    )
    return f'"{escaped}"'


def fmt_list(items, indent: str = "\t\t\t\t") -> str:
    if not items:
        return "()"
    inner = "".join(f"{indent}{q(item)},\n" for item in items)
    return f"(\n{inner}{indent[:-1]})"


def fmt_settings(settings: dict, indent: str = "\t\t\t\t") -> str:
    lines = []
    for k in sorted(settings.keys()):
        v = settings[k]
        if isinstance(v, (list, tuple)):
            lines.append(f"{indent}{q(k)} = {fmt_list(v, indent + '\t')};")
        else:
            lines.append(f"{indent}{q(k)} = {q(str(v))};")
    return "\n".join(lines)


# Discover Swift sources in App/; default to App/BuddiesApp.swift before App/ is populated.
swift_rel_paths = []
if app_dir.is_dir():
    for path in sorted(app_dir.rglob("*.swift")):
        rel = path.relative_to(app_dir).as_posix()
        swift_rel_paths.append(rel)
if not swift_rel_paths:
    swift_rel_paths = ["BuddiesApp.swift"]

support_files = [
    ("Info.plist", "text.plist.xml"),
    ("Buddies.entitlements", "text.plist.entitlements"),
]

# Core object IDs
PROJECT_ID = oid("project")
MAIN_GROUP_ID = oid("group:main")
APP_GROUP_ID = oid("group:App")
PRODUCTS_GROUP_ID = oid("group:Products")
TARGET_ID = oid("target:Buddies")
PRODUCT_REF_ID = oid("product:Buddies.app")
LOCAL_PKG_REF_ID = oid("pkgref:BuddiesMobile")

SOURCES_PHASE_ID = oid("phase:sources")
FRAMEWORKS_PHASE_ID = oid("phase:frameworks")
RESOURCES_PHASE_ID = oid("phase:resources")

PROJECT_CONFIG_LIST_ID = oid("configlist:project")
PROJECT_DEBUG_ID = oid("config:project:Debug")
PROJECT_RELEASE_ID = oid("config:project:Release")

TARGET_CONFIG_LIST_ID = oid("configlist:target:Buddies")
TARGET_DEBUG_ID = oid("config:target:Buddies:Debug")
TARGET_RELEASE_ID = oid("config:target:Buddies:Release")

# File & build file entries
swift_file_entries = []
for rel in swift_rel_paths:
    swift_file_entries.append(
        {
            "rel": rel,
            "name": os.path.basename(rel),
            "file_id": oid(f"fileref:App/{rel}"),
            "build_id": oid(f"buildfile:App/{rel}"),
        }
    )

support_file_entries = []
for rel, ftype in support_files:
    support_file_entries.append(
        {
            "rel": rel,
            "ftype": ftype,
            "file_id": oid(f"fileref:App/{rel}"),
        }
    )

pkg_product_entries = []
for prod in LOCAL_PACKAGE_PRODUCTS:
    pkg_product_entries.append(
        {
            "name": prod,
            "dep_id": oid(f"pkgdep:{prod}"),
            "build_id": oid(f"buildfile:pkg:{prod}"),
        }
    )

# Build configuration dictionaries
project_common = {
    "ALWAYS_SEARCH_USER_PATHS": "NO",
    "ASSETCATALOG_COMPILER_GENERATE_SWIFT_ASSET_SYMBOL_EXTENSIONS": "YES",
    "CLANG_ANALYZER_NONNULL": "YES",
    "CLANG_ANALYZER_NUMBER_OBJECT_CONVERSION": "YES_AGGRESSIVE",
    "CLANG_CXX_LANGUAGE_STANDARD": "gnu++20",
    "CLANG_ENABLE_MODULES": "YES",
    "CLANG_ENABLE_OBJC_ARC": "YES",
    "CLANG_ENABLE_OBJC_WEAK": "YES",
    "CLANG_WARN_BLOCK_CAPTURE_AUTORELEASING": "YES",
    "CLANG_WARN_BOOL_CONVERSION": "YES",
    "CLANG_WARN_COMMA": "YES",
    "CLANG_WARN_CONSTANT_CONVERSION": "YES",
    "CLANG_WARN_DEPRECATED_OBJC_IMPLEMENTATIONS": "YES",
    "CLANG_WARN_DIRECT_OBJC_ISA_USAGE": "YES_ERROR",
    "CLANG_WARN_DOCUMENTATION_COMMENTS": "YES",
    "CLANG_WARN_EMPTY_BODY": "YES",
    "CLANG_WARN_ENUM_CONVERSION": "YES",
    "CLANG_WARN_INFINITE_RECURSION": "YES",
    "CLANG_WARN_INT_CONVERSION": "YES",
    "CLANG_WARN_NON_LITERAL_NULL_CONVERSION": "YES",
    "CLANG_WARN_OBJC_IMPLICIT_RETAIN_SELF": "YES",
    "CLANG_WARN_OBJC_LITERAL_CONVERSION": "YES",
    "CLANG_WARN_OBJC_ROOT_CLASS": "YES_ERROR",
    "CLANG_WARN_QUOTED_INCLUDE_IN_FRAMEWORK_HEADER": "YES",
    "CLANG_WARN_RANGE_LOOP_ANALYSIS": "YES",
    "CLANG_WARN_STRICT_PROTOTYPES": "YES",
    "CLANG_WARN_SUSPICIOUS_MOVE": "YES",
    "CLANG_WARN_UNGUARDED_AVAILABILITY": "YES_AGGRESSIVE",
    "CLANG_WARN_UNREACHABLE_CODE": "YES",
    "CLANG_WARN__DUPLICATE_METHOD_MATCH": "YES",
    "COPY_PHASE_STRIP": "NO",
    "ENABLE_STRICT_OBJC_MSGSEND": "YES",
    "ENABLE_USER_SCRIPT_SANDBOXING": "YES",
    "GCC_C_LANGUAGE_STANDARD": "gnu17",
    "GCC_NO_COMMON_BLOCKS": "YES",
    "GCC_WARN_64_TO_32_BIT_CONVERSION": "YES",
    "GCC_WARN_ABOUT_RETURN_TYPE": "YES_ERROR",
    "GCC_WARN_UNDECLARED_SELECTOR": "YES",
    "GCC_WARN_UNINITIALIZED_AUTOS": "YES_AGGRESSIVE",
    "GCC_WARN_UNUSED_FUNCTION": "YES",
    "GCC_WARN_UNUSED_VARIABLE": "YES",
    "IPHONEOS_DEPLOYMENT_TARGET": "18.0",
    "LOCALIZATION_PREFERS_STRING_CATALOGS": "YES",
    "MACOSX_DEPLOYMENT_TARGET": "15.0",
    "MTL_FAST_MATH": "YES",
    "SDKROOT": "auto",
    "STRING_CATALOG_GENERATE_SYMBOLS": "YES",
    "SWIFT_VERSION": "6.0",
}

project_debug = {
    **project_common,
    "DEBUG_INFORMATION_FORMAT": "dwarf",
    "ENABLE_TESTABILITY": "YES",
    "GCC_DYNAMIC_NO_PIC": "NO",
    "GCC_OPTIMIZATION_LEVEL": "0",
    "GCC_PREPROCESSOR_DEFINITIONS": ["DEBUG=1", "$(inherited)"],
    "MTL_ENABLE_DEBUG_INFO": "INCLUDE_SOURCE",
    "ONLY_ACTIVE_ARCH": "YES",
    "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG $(inherited)",
    "SWIFT_OPTIMIZATION_LEVEL": "-Onone",
}

project_release = {
    **project_common,
    "DEBUG_INFORMATION_FORMAT": "dwarf-with-dsym",
    "ENABLE_NS_ASSERTIONS": "NO",
    "MTL_ENABLE_DEBUG_INFO": "NO",
    "SWIFT_COMPILATION_MODE": "wholemodule",
    "SWIFT_OPTIMIZATION_LEVEL": "-O",
}

target_common = {
    "CODE_SIGN_ENTITLEMENTS": "App/Buddies.entitlements",
    "CODE_SIGN_STYLE": "Automatic",
    "CURRENT_PROJECT_VERSION": "1",
    "DEAD_CODE_STRIPPING": "YES",
    "ENABLE_PREVIEWS": "YES",
    "ENABLE_USER_SCRIPT_SANDBOXING": "YES",
    "GENERATE_INFOPLIST_FILE": "NO",
    "INFOPLIST_FILE": "App/Info.plist",
    "IPHONEOS_DEPLOYMENT_TARGET": "18.0",
    "LD_RUNPATH_SEARCH_PATHS": [
        "$(inherited)",
        "@executable_path/Frameworks",
    ],
    "LD_RUNPATH_SEARCH_PATHS[sdk=macosx*]": [
        "$(inherited)",
        "@executable_path/../Frameworks",
    ],
    "MACOSX_DEPLOYMENT_TARGET": "15.0",
    "MARKETING_VERSION": "0.1.0",
    "PRODUCT_BUNDLE_IDENTIFIER": BUNDLE_ID,
    "PRODUCT_NAME": PRODUCT_NAME,
    "SDKROOT": "auto",
    "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator macosx",
    "SUPPORTS_MACCATALYST": "NO",
    "SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD": "NO",
    "SWIFT_STRICT_CONCURRENCY": "complete",
    "SWIFT_VERSION": "6.0",
    "TARGETED_DEVICE_FAMILY": "1,2",
}

target_debug = {
    **target_common,
    "DEBUG_INFORMATION_FORMAT": "dwarf",
    "ONLY_ACTIVE_ARCH": "YES",
    "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG $(inherited)",
    "SWIFT_OPTIMIZATION_LEVEL": "-Onone",
}

target_release = {
    **target_common,
    "DEBUG_INFORMATION_FORMAT": "dwarf-with-dsym",
    "ENABLE_NS_ASSERTIONS": "NO",
    "SWIFT_COMPILATION_MODE": "wholemodule",
    "SWIFT_OPTIMIZATION_LEVEL": "-O",
    "VALIDATE_PRODUCT": "YES",
}

# Build sections
pbx_build_files = []
for entry in swift_file_entries:
    pbx_build_files.append(
        f'\t\t{entry["build_id"]} /* {entry["name"]} in Sources */ = {{isa = PBXBuildFile; fileRef = {entry["file_id"]} /* {entry["name"]} */; }};'
    )
for entry in pkg_product_entries:
    pbx_build_files.append(
        f'\t\t{entry["build_id"]} /* {entry["name"]} in Frameworks */ = {{isa = PBXBuildFile; productRef = {entry["dep_id"]} /* {entry["name"]} */; }};'
    )

pbx_file_refs = [
    f'\t\t{PRODUCT_REF_ID} /* {PRODUCT_NAME}.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = {PRODUCT_NAME}.app; sourceTree = BUILT_PRODUCTS_DIR; }};'
]
for entry in swift_file_entries:
    pbx_file_refs.append(
        f'\t\t{entry["file_id"]} /* {entry["rel"]} */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = {q(entry["rel"])}; sourceTree = "<group>"; }};'
    )
for entry in support_file_entries:
    pbx_file_refs.append(
        f'\t\t{entry["file_id"]} /* {entry["rel"]} */ = {{isa = PBXFileReference; lastKnownFileType = {q(entry["ftype"])}; path = {q(entry["rel"])}; sourceTree = "<group>"; }};'
    )

app_group_children = [
    f'\t\t\t\t{e["file_id"]} /* {e["rel"]} */,' for e in swift_file_entries
] + [
    f'\t\t\t\t{e["file_id"]} /* {e["rel"]} */,' for e in support_file_entries
]

sources_phase_files = [
    f'\t\t\t\t{e["build_id"]} /* {e["name"]} in Sources */,' for e in swift_file_entries
]
frameworks_phase_files = [
    f'\t\t\t\t{e["build_id"]} /* {e["name"]} in Frameworks */,' for e in pkg_product_entries
]
pkg_dep_refs = [
    f'\t\t\t\t{e["dep_id"]} /* {e["name"]} */,' for e in pkg_product_entries
]
pkg_dep_objects = [
    "\n".join(
        [
            f'\t\t{e["dep_id"]} /* {e["name"]} */ = {{',
            "\t\t\tisa = XCSwiftPackageProductDependency;",
            f'\t\t\tpackage = {LOCAL_PKG_REF_ID} /* XCLocalSwiftPackageReference "." */;',
            f'\t\t\tproductName = {q(e["name"])};',
            "\t\t};",
        ]
    )
    for e in pkg_product_entries
]

pbxproj = f"""// !$*UTF8*$!
{{
	archiveVersion = 1;
	classes = {{
	}};
	objectVersion = 56;
	objects = {{

/* Begin PBXBuildFile section */
{chr(10).join(pbx_build_files)}
/* End PBXBuildFile section */

/* Begin PBXFileReference section */
{chr(10).join(pbx_file_refs)}
/* End PBXFileReference section */

/* Begin PBXFrameworksBuildPhase section */
		{FRAMEWORKS_PHASE_ID} /* Frameworks */ = {{
			isa = PBXFrameworksBuildPhase;
			buildActionMask = 2147483647;
			files = (
{chr(10).join(frameworks_phase_files)}
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXFrameworksBuildPhase section */

/* Begin PBXGroup section */
		{MAIN_GROUP_ID} = {{
			isa = PBXGroup;
			children = (
				{APP_GROUP_ID} /* App */,
				{PRODUCTS_GROUP_ID} /* Products */,
			);
			sourceTree = "<group>";
		}};
		{APP_GROUP_ID} /* App */ = {{
			isa = PBXGroup;
			children = (
{chr(10).join(app_group_children)}
			);
			path = App;
			sourceTree = "<group>";
		}};
		{PRODUCTS_GROUP_ID} /* Products */ = {{
			isa = PBXGroup;
			children = (
				{PRODUCT_REF_ID} /* {PRODUCT_NAME}.app */,
			);
			name = Products;
			sourceTree = "<group>";
		}};
/* End PBXGroup section */

/* Begin PBXNativeTarget section */
		{TARGET_ID} /* {PRODUCT_NAME} */ = {{
			isa = PBXNativeTarget;
			buildConfigurationList = {TARGET_CONFIG_LIST_ID} /* Build configuration list for PBXNativeTarget "{PRODUCT_NAME}" */;
			buildPhases = (
				{SOURCES_PHASE_ID} /* Sources */,
				{FRAMEWORKS_PHASE_ID} /* Frameworks */,
				{RESOURCES_PHASE_ID} /* Resources */,
			);
			buildRules = (
			);
			dependencies = (
			);
			name = {PRODUCT_NAME};
			packageProductDependencies = (
{chr(10).join(pkg_dep_refs)}
			);
			productName = {PRODUCT_NAME};
			productReference = {PRODUCT_REF_ID} /* {PRODUCT_NAME}.app */;
			productType = "com.apple.product-type.application";
		}};
/* End PBXNativeTarget section */

/* Begin PBXProject section */
		{PROJECT_ID} /* Project object */ = {{
			isa = PBXProject;
			attributes = {{
				BuildIndependentTargetsInParallel = 1;
				LastSwiftUpdateCheck = 2600;
				LastUpgradeCheck = 2600;
				TargetAttributes = {{
					{TARGET_ID} = {{
						CreatedOnToolsVersion = 26.0.1;
					}};
				}};
			}};
			buildConfigurationList = {PROJECT_CONFIG_LIST_ID} /* Build configuration list for PBXProject "{PRODUCT_NAME}" */;
			compatibilityVersion = "Xcode 15.0";
			developmentRegion = en;
			hasScannedForEncodings = 0;
			knownRegions = (
				en,
				Base,
			);
			mainGroup = {MAIN_GROUP_ID};
			packageReferences = (
				{LOCAL_PKG_REF_ID} /* XCLocalSwiftPackageReference "." */,
			);
			productRefGroup = {PRODUCTS_GROUP_ID} /* Products */;
			projectDirPath = "";
			projectRoot = "";
			targets = (
				{TARGET_ID} /* {PRODUCT_NAME} */,
			);
		}};
/* End PBXProject section */

/* Begin PBXResourcesBuildPhase section */
		{RESOURCES_PHASE_ID} /* Resources */ = {{
			isa = PBXResourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXResourcesBuildPhase section */

/* Begin PBXSourcesBuildPhase section */
		{SOURCES_PHASE_ID} /* Sources */ = {{
			isa = PBXSourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
{chr(10).join(sources_phase_files)}
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXSourcesBuildPhase section */

/* Begin XCBuildConfiguration section */
		{PROJECT_DEBUG_ID} /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
{fmt_settings(project_debug)}
			}};
			name = Debug;
		}};
		{PROJECT_RELEASE_ID} /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
{fmt_settings(project_release)}
			}};
			name = Release;
		}};
		{TARGET_DEBUG_ID} /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
{fmt_settings(target_debug)}
			}};
			name = Debug;
		}};
		{TARGET_RELEASE_ID} /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
{fmt_settings(target_release)}
			}};
			name = Release;
		}};
/* End XCBuildConfiguration section */

/* Begin XCConfigurationList section */
		{PROJECT_CONFIG_LIST_ID} /* Build configuration list for PBXProject "{PRODUCT_NAME}" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{PROJECT_DEBUG_ID} /* Debug */,
				{PROJECT_RELEASE_ID} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
		{TARGET_CONFIG_LIST_ID} /* Build configuration list for PBXNativeTarget "{PRODUCT_NAME}" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{TARGET_DEBUG_ID} /* Debug */,
				{TARGET_RELEASE_ID} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
/* End XCConfigurationList section */

/* Begin XCLocalSwiftPackageReference section */
		{LOCAL_PKG_REF_ID} /* XCLocalSwiftPackageReference "." */ = {{
			isa = XCLocalSwiftPackageReference;
			relativePath = .;
		}};
/* End XCLocalSwiftPackageReference section */

/* Begin XCSwiftPackageProductDependency section */
{chr(10).join(pkg_dep_objects)}
/* End XCSwiftPackageProductDependency section */
	}};
	rootObject = {PROJECT_ID} /* Project object */;
}}
"""

scheme = f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme
   LastUpgradeVersion = "2600"
   version = "1.7">
   <BuildAction
      parallelizeBuildables = "YES"
      buildImplicitDependencies = "YES"
      buildArchitectures = "Automatic">
      <BuildActionEntries>
         <BuildActionEntry
            buildForTesting = "YES"
            buildForRunning = "YES"
            buildForProfiling = "YES"
            buildForArchiving = "YES"
            buildForAnalyzing = "YES">
            <BuildableReference
               BuildableIdentifier = "primary"
               BlueprintIdentifier = "{TARGET_ID}"
               BuildableName = "{PRODUCT_NAME}.app"
               BlueprintName = "{PRODUCT_NAME}"
               ReferencedContainer = "container:Buddies.xcodeproj">
            </BuildableReference>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <TestAction
      buildConfiguration = "Debug"
      selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB"
      selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB"
      shouldUseLaunchSchemeArgsEnv = "YES"
      shouldAutocreateTestPlan = "YES">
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
            BlueprintIdentifier = "{TARGET_ID}"
            BuildableName = "{PRODUCT_NAME}.app"
            BlueprintName = "{PRODUCT_NAME}"
            ReferencedContainer = "container:Buddies.xcodeproj">
         </BuildableReference>
      </BuildableProductRunnable>
   </LaunchAction>
   <ProfileAction
      buildConfiguration = "Release"
      shouldUseLaunchSchemeArgsEnv = "YES"
      savedToolIdentifier = ""
      useCustomWorkingDirectory = "NO"
      debugDocumentVersioning = "YES">
      <BuildableProductRunnable
         runnableDebuggingMode = "0">
         <BuildableReference
            BuildableIdentifier = "primary"
            BlueprintIdentifier = "{TARGET_ID}"
            BuildableName = "{PRODUCT_NAME}.app"
            BlueprintName = "{PRODUCT_NAME}"
            ReferencedContainer = "container:Buddies.xcodeproj">
         </BuildableReference>
      </BuildableProductRunnable>
   </ProfileAction>
   <AnalyzeAction
      buildConfiguration = "Debug">
   </AnalyzeAction>
   <ArchiveAction
      buildConfiguration = "Release"
      revealArchiveInOrganizer = "YES">
   </ArchiveAction>
</Scheme>
"""

xcodeproj_dir.mkdir(parents=True, exist_ok=True)
schemes_dir.mkdir(parents=True, exist_ok=True)

pbxproj_path = xcodeproj_dir / "project.pbxproj"
pbxproj_path.write_text(pbxproj, encoding="utf-8")

scheme_path = schemes_dir / "Buddies.xcscheme"
scheme_path.write_text(scheme, encoding="utf-8")

print(f"[generate-xcodeproj] Wrote {pbxproj_path} ({len(swift_file_entries)} Swift source(s))")
print(f"[generate-xcodeproj] Wrote {scheme_path}")
PYEOF
