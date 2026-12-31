cmake_minimum_required(VERSION 3.21)
project(barc_chromium_native LANGUAGES C CXX OBJC OBJCXX)

if(NOT APPLE)
  message(FATAL_ERROR "Barc native Chromium CEF bridge currently targets macOS.")
endif()

if(NOT DEFINED CEF_ROOT OR NOT EXISTS "${CEF_ROOT}/CMakeLists.txt")
  message(FATAL_ERROR "Pass -DCEF_ROOT=/path/to/cef_binary_..._macosarm64_minimal")
endif()

set(CMAKE_CONFIGURATION_TYPES Release Debug)
if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release)
endif()

set(CMAKE_OSX_DEPLOYMENT_TARGET "14.0" CACHE STRING "" FORCE)
set(CMAKE_OSX_ARCHITECTURES "arm64" CACHE STRING "" FORCE)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_OBJCXX_STANDARD 20)
set(USE_SANDBOX ON CACHE BOOL "Keep Chromium macOS Seatbelt sandbox enabled" FORCE)

set(CMAKE_MODULE_PATH ${CMAKE_MODULE_PATH} "${CEF_ROOT}/cmake")
find_package(CEF REQUIRED)

# Build CEF's C++ wrapper static library.
add_subdirectory("${CEF_LIBCEF_DLL_WRAPPER_PATH}" libcef_dll_wrapper)

# 1. Dynamically loaded Objective-C++ bridge library (loaded via dlopen from Barc).
add_library(barc_chromium_bridge SHARED
  src/BarcChromiumBridge.mm
)

target_include_directories(barc_chromium_bridge PRIVATE
  "${CMAKE_CURRENT_SOURCE_DIR}/include"
  "${CEF_INCLUDE_PATH}"
)
target_compile_definitions(barc_chromium_bridge PRIVATE
  ${CEF_COMPILER_DEFINES}
  $<$<CONFIG:Release>:${CEF_COMPILER_DEFINES_RELEASE}>
  $<$<CONFIG:Debug>:${CEF_COMPILER_DEFINES_DEBUG}>
)
target_compile_options(barc_chromium_bridge PRIVATE
  -std=c++20
  -fobjc-arc
  -fobjc-call-cxx-cdtors
  -fno-exceptions
  -fno-rtti
  -fvisibility=hidden
  -fvisibility-inlines-hidden
  -Wall
  -Wextra
  -Wno-unused-parameter
  -Wno-missing-field-initializers
  -Wno-deprecated-declarations
)
target_link_libraries(barc_chromium_bridge PRIVATE
  libcef_dll_wrapper
  "-framework AppKit"
  "-framework Cocoa"
  "-framework Foundation"
  "-framework QuartzCore"
  "-framework IOSurface"
)
set_target_properties(barc_chromium_bridge PROPERTIES
  OUTPUT_NAME "barc_chromium_bridge"
  INSTALL_NAME_DIR "@rpath"
  BUILD_WITH_INSTALL_RPATH ON
)

# 2. Sandboxed Chromium subprocess helper executable (copied into the 5 Helper.app bundles).
add_executable(barc_chromium_helper
  src/BarcChromiumHelperMain.mm
)

SET_EXECUTABLE_TARGET_PROPERTIES(barc_chromium_helper)
target_include_directories(barc_chromium_helper PRIVATE
  "${CEF_INCLUDE_PATH}"
)
target_compile_options(barc_chromium_helper PRIVATE
  -std=c++20
  -fobjc-arc
  -Wno-unused-parameter
)
target_link_libraries(barc_chromium_helper PRIVATE
  libcef_dll_wrapper
  "-framework AppKit"
  "-framework Cocoa"
  "-framework Foundation"
)
set_target_properties(barc_chromium_helper PROPERTIES
  OUTPUT_NAME "barc_chromium_helper"
)
