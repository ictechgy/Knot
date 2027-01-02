# SPDX-License-Identifier: GPL-3.0-only
# Builds libknot_pairing_jni for the NDK, and for the JVM of the computer that runs the tests.
cmake_minimum_required(VERSION 3.22)
project(KnotPairingJni LANGUAGES C CXX)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

# The same pinned sources as every other platform: static BoringSSL, OPENSSL_NO_ASM=ON.
add_subdirectory("${CMAKE_CURRENT_SOURCE_DIR}/../../../../../pairing" pairing EXCLUDE_FROM_ALL)
# A newer compiler's extra warning in the vendored sources must not break this build.
foreach(vendored crypto fipsmodule)
  if(TARGET ${vendored})
    target_compile_options(${vendored} PRIVATE -Wno-error)
  endif()
endforeach()

add_library(knot_pairing_jni SHARED knot_pairing_jni.cpp)
target_compile_options(knot_pairing_jni PRIVATE -Wall -Wextra -Werror)
set_target_properties(knot_pairing_jni PROPERTIES CXX_VISIBILITY_PRESET hidden VISIBILITY_INLINES_HIDDEN ON)
target_link_libraries(knot_pairing_jni PRIVATE KnotNativePairing)
if(NOT ANDROID)
  find_package(JNI REQUIRED)
  target_include_directories(knot_pairing_jni PRIVATE ${JNI_INCLUDE_DIRS})
endif()
if(NOT APPLE)
  # Only the JNI entry points leave the library, never BoringSSL's symbols.
  target_link_options(knot_pairing_jni PRIVATE -Wl,--exclude-libs,ALL -Wl,--no-undefined)
endif()
