cmake_minimum_required(VERSION 3.15)
project(Triton2Mac LANGUAGES C CXX OBJC OBJCXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0")

# Require Xcode generator if we are building the driverkit extension or
# the SwiftUI app. The daemon target alone still builds under Makefiles.
if(NOT CMAKE_GENERATOR STREQUAL "Xcode")
    message(WARNING "Building DriverKit requires the Xcode generator (cmake -G Xcode). The driver and SwiftUI app targets will not be built.")
endif()

# Swift is only enabled under Xcode generator (no point trying to build
# the SwiftUI app under Makefiles).
if(CMAKE_GENERATOR STREQUAL "Xcode")
    enable_language(Swift)
endif()

# Global Xcode settings
set(CMAKE_XCODE_ATTRIBUTE_ONLY_ACTIVE_ARCH "YES")
set(CMAKE_XCODE_ATTRIBUTE_CLANG_ENABLE_OBJC_ARC "YES")

# Apple Developer team ID for signing. Read from environment so a
# personal identifier doesn't live in the repo. Same pattern as the
# CODE_SIGN_IDENTITY env var already consumed by build_driver.sh /
# build_all.sh. Set in your shell:
#   export DEVELOPMENT_TEAM=YOURTEAMID
# or pass on the cmake command line:
#   cmake -G Xcode -B build/xcode -DDEVELOPMENT_TEAM=YOURTEAMID
# If absent, Xcode automatic signing will fail at build time; CMake
# emits a warning here so the cause is obvious.
if(NOT DEFINED DEVELOPMENT_TEAM AND DEFINED ENV{DEVELOPMENT_TEAM})
    set(DEVELOPMENT_TEAM "$ENV{DEVELOPMENT_TEAM}")
endif()
if(NOT DEVELOPMENT_TEAM)
    message(WARNING
        "DEVELOPMENT_TEAM is not set — signed Xcode builds (the DriverKit "
        "extension and the SwiftUI app) will fail. Set it via "
        "`export DEVELOPMENT_TEAM=YOURTEAMID` or `cmake -DDEVELOPMENT_TEAM=...`.")
endif()

if(NOT DEFINED DRIVER_CF_BUNDLE_VERSION)
    set(DRIVER_CF_BUNDLE_VERSION "1")
endif()

set(TRITON2MAC_SUPPORTED_APP_BUNDLE_ID "com.samto6.Triton2Mac")
set(TRITON2MAC_SUPPORTED_DAEMON_BUNDLE_ID "com.samto6.Triton2Mac.daemon")
set(TRITON2MAC_SUPPORTED_DRIVER_BUNDLE_ID "com.samto6.Triton2Mac.driver")

# Bundle identifiers. These are intentionally fixed until the hard-coded
# runtime gates and Info.plists are templated as one larger refactor.
set(TRITON2MAC_APP_BUNDLE_ID "${TRITON2MAC_SUPPORTED_APP_BUNDLE_ID}"
    CACHE STRING "Host app bundle identifier")
set(TRITON2MAC_DAEMON_BUNDLE_ID "${TRITON2MAC_SUPPORTED_DAEMON_BUNDLE_ID}"
    CACHE STRING "Helper daemon bundle identifier")
set(TRITON2MAC_DRIVER_BUNDLE_ID "${TRITON2MAC_SUPPORTED_DRIVER_BUNDLE_ID}"
    CACHE STRING "DriverKit system extension bundle identifier")

if(NOT TRITON2MAC_APP_BUNDLE_ID STREQUAL TRITON2MAC_SUPPORTED_APP_BUNDLE_ID
   OR NOT TRITON2MAC_DAEMON_BUNDLE_ID STREQUAL TRITON2MAC_SUPPORTED_DAEMON_BUNDLE_ID
   OR NOT TRITON2MAC_DRIVER_BUNDLE_ID STREQUAL TRITON2MAC_SUPPORTED_DRIVER_BUNDLE_ID)
    message(FATAL_ERROR
        "Custom TRITON2MAC_*_BUNDLE_ID values are not supported yet. "
        "The Info.plists and runtime DriverKit gates still contain fixed "
        "com.samto6.Triton2Mac identifiers.")
endif()

set(TRITON2MAC_DRIVERKIT_DEPLOYMENT_TARGET "22.0" CACHE STRING
    "Minimum DriverKit deployment target for the VirtualTritonDriver dext")

option(TRITON2MAC_DISTRIBUTION_SIGNING
    "Use manual Developer ID signing with explicit distribution profiles"
    OFF)
set(TRITON2MAC_DISTRIBUTION_CODE_SIGN_IDENTITY ""
    CACHE STRING "Developer ID Application identity for distribution signing")
set(TRITON2MAC_APP_PROFILE_SPECIFIER ""
    CACHE STRING "Developer ID provisioning profile for the host app")
set(TRITON2MAC_DAEMON_PROFILE_SPECIFIER ""
    CACHE STRING "Developer ID provisioning profile for the helper daemon")
set(TRITON2MAC_DRIVER_PROFILE_SPECIFIER ""
    CACHE STRING "DriverKit distribution provisioning profile for the dext")

if(TRITON2MAC_DISTRIBUTION_SIGNING)
    foreach(required_var IN ITEMS
            TRITON2MAC_DISTRIBUTION_CODE_SIGN_IDENTITY
            TRITON2MAC_APP_PROFILE_SPECIFIER
            TRITON2MAC_DAEMON_PROFILE_SPECIFIER
            TRITON2MAC_DRIVER_PROFILE_SPECIFIER)
        if("${${required_var}}" STREQUAL "")
            message(FATAL_ERROR
                "${required_var} is required when "
                "TRITON2MAC_DISTRIBUTION_SIGNING=ON")
        endif()
    endforeach()
endif()

if(NOT DEFINED TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS AND DEFINED ENV{TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS})
    set(TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS "$ENV{TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS}" CACHE BOOL
        "Use broad local-development DriverKit user-client access")
endif()
option(TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS
    "Use broad local-development DriverKit user-client access"
    OFF)

if(TRITON2MAC_DISTRIBUTION_SIGNING AND TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS)
    message(FATAL_ERROR
        "TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS is not allowed with "
        "TRITON2MAC_DISTRIBUTION_SIGNING=ON")
endif()

if(TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS)
    set(TRITON2MAC_REQUIRE_DRIVERKIT_USERCLIENT_ACCESS OFF)
    set(TRITON2MAC_DRIVER_ENTITLEMENTS "${CMAKE_CURRENT_SOURCE_DIR}/VirtualTritonDriver/VirtualTritonDriver.entitlements")
    message(WARNING
        "TRITON2MAC_ALLOW_ANY_USERCLIENT_ACCESS=1 is enabled. The dext will "
        "allow any local process to open its DriverKit user client. Use only "
        "for local development.")
else()
    set(TRITON2MAC_REQUIRE_DRIVERKIT_USERCLIENT_ACCESS ON)
    set(TRITON2MAC_DRIVER_ENTITLEMENTS "${CMAKE_CURRENT_SOURCE_DIR}/VirtualTritonDriver/VirtualTritonDriver.strict.entitlements")
endif()

# ----------------------------------------------------
# Target: VirtualTritonDriver (DriverKit Extension)
# ----------------------------------------------------
if(CMAKE_GENERATOR STREQUAL "Xcode")
    set_source_files_properties(
        VirtualTritonDriver/VirtualTritonDriver.iig
        PROPERTIES
        XCODE_EXPLICIT_FILE_TYPE "sourcecode.iig"
    )

    add_library(VirtualTritonDriver MODULE
        VirtualTritonDriver/VirtualTritonDriver.cpp
        VirtualTritonDriver/VirtualTritonDriver.iig
        ${CMAKE_CURRENT_SOURCE_DIR}/build/generated/VirtualTritonDriver.iig.cpp
    )

    target_include_directories(VirtualTritonDriver PRIVATE
        ${CMAKE_CURRENT_SOURCE_DIR}/build/generated
    )

    target_link_libraries(VirtualTritonDriver
        "-framework DriverKit"
        "-framework HIDDriverKit"
    )

    if(TRITON2MAC_REQUIRE_DRIVERKIT_USERCLIENT_ACCESS)
        target_compile_definitions(VirtualTritonDriver PRIVATE
            TRITON2MAC_REQUIRE_DRIVERKIT_USERCLIENT_ACCESS=1
        )
    endif()

    set_target_properties(VirtualTritonDriver PROPERTIES
        # macOS 26 path: rely on Xcode's automatic signing with your Apple
        # Developer team. Sign-on-build with the development variants of
        # the DriverKit family entitlements. The upstream JoyCon2Mac setup
        # pinned CODE_SIGN_IDENTITY="" / CODE_SIGNING_REQUIRED=NO, which
        # forces unsigned output and is only loadable on a Mac with SIP
        # disabled + `systemextensionsctl developer on`. Those flags are
        # removed here so a signed development build can be loaded on a
        # stock SIP-enabled macOS 26 system.
        #
        # XCODE_PRODUCT_TYPE tells Xcode this is a DriverKit extension, not
        # a generic loadable bundle. Without it, the Signing & Capabilities
        # UI reports "Provisioning Profile: None Required" and skips the
        # DriverKit signing rules — sysextd then rejects the dext at load
        # time because it lacks an embedded development profile.
        XCODE_PRODUCT_TYPE "com.apple.product-type.driver-extension"
        # PRODUCT_NAME drives the bundle filename ("$(PRODUCT_NAME).dext")
        # AND the executable name inside the bundle. sysextd requires the
        # .dext filename (sans extension) to match CFBundleIdentifier
        # exactly — otherwise activation fails with "Extension not found
        # in App bundle". Setting PRODUCT_NAME here keeps Xcode in sync
        # with the bundle ID without us having to rename the bundle post-
        # build.
        XCODE_ATTRIBUTE_PRODUCT_NAME "${TRITON2MAC_DRIVER_BUNDLE_ID}"
        # CMake's add_library(MODULE) defaults the output filename to
        # "libNAME.so" on Apple platforms. That decoration leaks into the
        # binary name inside the dext bundle even when PRODUCT_NAME is set,
        # producing "lib$(PRODUCT_NAME).so" which doesn't match
        # CFBundleExecutable / sysextd's expectations.
        # Empty PREFIX and SUFFIX disable the decoration so the binary
        # filename comes purely from PRODUCT_NAME.
        PREFIX ""
        SUFFIX ""
        XCODE_ATTRIBUTE_CODE_SIGN_STYLE "Automatic"
        # DEVELOPMENT_TEAM is read from the environment at configure time;
        # see the global section near the top of this file. The team must
        # be set explicitly on each Xcode target because the Xcode UI's
        # automatic-signing flow bakes it into the .xcodeproj, which any
        # `cmake -G Xcode` regen would otherwise wipe.
        XCODE_ATTRIBUTE_DEVELOPMENT_TEAM "${DEVELOPMENT_TEAM}"
        # PRODUCT_BUNDLE_IDENTIFIER is what Xcode's signing UI reads and what
        # gets used to look up a provisioning profile from the developer
        # portal. Distinct from INFOPLIST_KEY_CFBundleIdentifier below, which
        # populates the generated Info.plist at build time. The two should
        # match exactly — and the .dext bundle filename in build_driver.sh
        # / build_all.sh must match this too (sysextd matches against the
        # filename, not the Info.plist).
        XCODE_ATTRIBUTE_PRODUCT_BUNDLE_IDENTIFIER "${TRITON2MAC_DRIVER_BUNDLE_ID}"
        XCODE_ATTRIBUTE_CODE_SIGN_ENTITLEMENTS "${TRITON2MAC_DRIVER_ENTITLEMENTS}"
        XCODE_ATTRIBUTE_WRAPPER_EXTENSION "dext"
        XCODE_ATTRIBUTE_MACH_O_TYPE "mh_execute"
        XCODE_ATTRIBUTE_SDKROOT "driverkit"
        XCODE_ATTRIBUTE_DRIVERKIT_DEPLOYMENT_TARGET "${TRITON2MAC_DRIVERKIT_DEPLOYMENT_TARGET}"
        XCODE_ATTRIBUTE_SYSTEM_HEADER_SEARCH_PATHS "$(inherited) $(SDKROOT)/System/DriverKit/usr/include"
        XCODE_ATTRIBUTE_USER_HEADER_SEARCH_PATHS "$(inherited) $(DERIVED_SOURCES_DIR)"
        XCODE_ATTRIBUTE_LIBRARY_SEARCH_PATHS "$(inherited) $(SDKROOT)/System/DriverKit/usr/lib"
        # Use a hand-managed Info.plist instead of letting Xcode auto-
        # generate one. The INFOPLIST_KEY_* mechanism only handles scalar
        # string values, so IOKitPersonalities (a nested dict) doesn't
        # round-trip correctly through it. Switching to a static file
        # lets us control every key including the personality dict.
        # Xcode still merges in the platform/SDK keys at build time
        # (CFBundleSupportedPlatforms, DTPlatformName, OSMinimumDriverKitVersion, etc.).
        XCODE_ATTRIBUTE_GENERATE_INFOPLIST_FILE "NO"
        XCODE_ATTRIBUTE_INFOPLIST_FILE "${CMAKE_CURRENT_SOURCE_DIR}/VirtualTritonDriver/Info.plist"
        XCODE_ATTRIBUTE_ENABLE_HARDENED_RUNTIME "YES"
        XCODE_ATTRIBUTE_MARKETING_VERSION "1.0.0"
        XCODE_ATTRIBUTE_CURRENT_PROJECT_VERSION "${DRIVER_CF_BUNDLE_VERSION}"
    )
    if(TRITON2MAC_DISTRIBUTION_SIGNING)
        set_target_properties(VirtualTritonDriver PROPERTIES
            XCODE_ATTRIBUTE_CODE_SIGN_STYLE "Manual"
            XCODE_ATTRIBUTE_CODE_SIGN_IDENTITY "${TRITON2MAC_DISTRIBUTION_CODE_SIGN_IDENTITY}"
            XCODE_ATTRIBUTE_PROVISIONING_PROFILE_SPECIFIER "${TRITON2MAC_DRIVER_PROFILE_SPECIFIER}"
            XCODE_ATTRIBUTE_OTHER_CODE_SIGN_FLAGS "--timestamp"
        )
    endif()
endif()

# ----------------------------------------------------
# Target: triton2mac (Daemon)
# ----------------------------------------------------
set(SOURCES
    daemon/main.mm
    daemon/TritonDecoder.cpp
    daemon/TritonTransport.mm
    daemon/DriverKitClient.mm
    daemon/JSONIPC.mm
    daemon/HapticPump.mm
)

set_source_files_properties(
    daemon/main.mm
    daemon/TritonTransport.mm
    daemon/DriverKitClient.mm
    daemon/JSONIPC.mm
    daemon/HapticPump.mm
    PROPERTIES COMPILE_FLAGS "-fobjc-arc"
)

set(HEADERS
    daemon/TritonDecoder.h
    daemon/TritonTransport.h
    daemon/TritonTransportMatcher.h
    daemon/DriverKitClient.h
    daemon/JSONIPC.h
    daemon/HapticPump.h
)

add_executable(triton2mac ${SOURCES} ${HEADERS})

target_include_directories(triton2mac PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/daemon
)

target_link_libraries(triton2mac
    "-framework Foundation"
    "-framework IOKit"
)

target_compile_options(triton2mac PRIVATE
    -Wall
    -Wextra
    -Wno-unused-parameter
)

if(CMAKE_GENERATOR STREQUAL "Xcode")
    set_target_properties(triton2mac PROPERTIES
        XCODE_ATTRIBUTE_CODE_SIGN_IDENTITY "-"
    )
endif()

set_target_properties(triton2mac PROPERTIES
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/bin"
)

if(CMAKE_GENERATOR STREQUAL "Xcode")
    add_executable(Triton2MacDaemon MACOSX_BUNDLE ${SOURCES} ${HEADERS})

    target_include_directories(Triton2MacDaemon PRIVATE
        ${CMAKE_CURRENT_SOURCE_DIR}/daemon
    )

    target_link_libraries(Triton2MacDaemon
        "-framework Foundation"
        "-framework IOKit"
    )

    target_compile_options(Triton2MacDaemon PRIVATE
        -Wall
        -Wextra
        -Wno-unused-parameter
    )

    set_target_properties(Triton2MacDaemon PROPERTIES
        MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/daemon/Triton2MacDaemon-Info.plist"
        XCODE_ATTRIBUTE_GENERATE_INFOPLIST_FILE "NO"
        XCODE_ATTRIBUTE_PRODUCT_BUNDLE_IDENTIFIER "${TRITON2MAC_DAEMON_BUNDLE_ID}"
        XCODE_ATTRIBUTE_PRODUCT_NAME "Triton2MacDaemon"
        XCODE_ATTRIBUTE_EXECUTABLE_NAME "triton2mac"
        XCODE_ATTRIBUTE_CODE_SIGN_STYLE "Automatic"
        XCODE_ATTRIBUTE_DEVELOPMENT_TEAM "${DEVELOPMENT_TEAM}"
        XCODE_ATTRIBUTE_ENABLE_HARDENED_RUNTIME "YES"
        XCODE_ATTRIBUTE_MARKETING_VERSION "1.0.0"
        XCODE_ATTRIBUTE_CURRENT_PROJECT_VERSION "${DRIVER_CF_BUNDLE_VERSION}"
        XCODE_ATTRIBUTE_MACOSX_DEPLOYMENT_TARGET "13.0"
    )
    if(TRITON2MAC_DISTRIBUTION_SIGNING)
        set_target_properties(Triton2MacDaemon PROPERTIES
            XCODE_ATTRIBUTE_CODE_SIGN_STYLE "Manual"
            XCODE_ATTRIBUTE_CODE_SIGN_IDENTITY "${TRITON2MAC_DISTRIBUTION_CODE_SIGN_IDENTITY}"
            XCODE_ATTRIBUTE_PROVISIONING_PROFILE_SPECIFIER "${TRITON2MAC_DAEMON_PROFILE_SPECIFIER}"
            XCODE_ATTRIBUTE_OTHER_CODE_SIGN_FLAGS "--timestamp"
        )
    endif()
    if(TRITON2MAC_REQUIRE_DRIVERKIT_USERCLIENT_ACCESS)
        set_target_properties(Triton2MacDaemon PROPERTIES
            XCODE_ATTRIBUTE_CODE_SIGN_ENTITLEMENTS "${CMAKE_CURRENT_SOURCE_DIR}/daemon/Triton2MacDaemon.driverkit-userclient.entitlements"
        )
    endif()
endif()

# ----------------------------------------------------
# Target: Triton2Mac (SwiftUI app)
#
# The reason this is an Xcode target and not (just) a swiftc invocation
# in build_gui.sh: the app claims `com.apple.developer.system-extension
# .install`, which is a restricted entitlement. AMFI refuses to launch
# code that carries a restricted entitlement unless that entitlement is
# backed by a provisioning profile. swiftc + raw codesign produces an
# app without a profile, AMFI rejects launch (error -413 "No matching
# profile found"). Making it a proper Xcode target lets Xcode's
# automatic signing register the App ID at developer.apple.com and
# download a profile that grants the entitlement.
# ----------------------------------------------------
if(CMAKE_GENERATOR STREQUAL "Xcode")
    file(GLOB TRITON2MAC_APP_SOURCES "${CMAKE_CURRENT_SOURCE_DIR}/Triton2MacApp/*.swift")

    add_executable(Triton2Mac MACOSX_BUNDLE ${TRITON2MAC_APP_SOURCES})

    set_target_properties(Triton2Mac PROPERTIES
        MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/Triton2MacApp/Info.plist"
        XCODE_ATTRIBUTE_GENERATE_INFOPLIST_FILE "NO"
        XCODE_ATTRIBUTE_PRODUCT_BUNDLE_IDENTIFIER "${TRITON2MAC_APP_BUNDLE_ID}"
        XCODE_ATTRIBUTE_PRODUCT_NAME "Triton2Mac"
        XCODE_ATTRIBUTE_CODE_SIGN_STYLE "Automatic"
        # See the matching note on the VirtualTritonDriver target above.
        XCODE_ATTRIBUTE_DEVELOPMENT_TEAM "${DEVELOPMENT_TEAM}"
        XCODE_ATTRIBUTE_CODE_SIGN_ENTITLEMENTS "${CMAKE_CURRENT_SOURCE_DIR}/Triton2MacApp/Triton2Mac.entitlements"
        XCODE_ATTRIBUTE_ENABLE_HARDENED_RUNTIME "YES"
        XCODE_ATTRIBUTE_SWIFT_VERSION "5.0"
        XCODE_ATTRIBUTE_MACOSX_DEPLOYMENT_TARGET "13.0"
        XCODE_ATTRIBUTE_SWIFT_OPTIMIZATION_LEVEL "-O"
        XCODE_ATTRIBUTE_MARKETING_VERSION "1.0.0"
        XCODE_ATTRIBUTE_CURRENT_PROJECT_VERSION "${DRIVER_CF_BUNDLE_VERSION}"
    )
    if(TRITON2MAC_DISTRIBUTION_SIGNING)
        set_target_properties(Triton2Mac PROPERTIES
            XCODE_ATTRIBUTE_CODE_SIGN_STYLE "Manual"
            XCODE_ATTRIBUTE_CODE_SIGN_IDENTITY "${TRITON2MAC_DISTRIBUTION_CODE_SIGN_IDENTITY}"
            XCODE_ATTRIBUTE_PROVISIONING_PROFILE_SPECIFIER "${TRITON2MAC_APP_PROFILE_SPECIFIER}"
            XCODE_ATTRIBUTE_OTHER_CODE_SIGN_FLAGS "--timestamp"
        )
    endif()

    target_link_libraries(Triton2Mac
        "-framework SwiftUI"
        "-framework AppKit"
        "-framework Combine"
        "-framework Security"
        "-framework SystemExtensions"
        "-framework UniformTypeIdentifiers"
    )

    # Ensure the dext target builds first so we can copy it into the .app
    # from a post-build step in build_all.sh (which still does the embed
    # + re-sign dance — keeping Xcode out of the dext-embed business
    # keeps the CMakeLists simpler).
    add_dependencies(Triton2Mac VirtualTritonDriver Triton2MacDaemon)
endif()

message(STATUS "Building Triton2Mac")
message(STATUS "  C++ Standard: ${CMAKE_CXX_STANDARD}")
message(STATUS "  macOS Target: ${CMAKE_OSX_DEPLOYMENT_TARGET}")
message(STATUS "  Build Type: ${CMAKE_BUILD_TYPE}")
message(STATUS "  Transports: USB + Puck (BLE not yet supported)")
