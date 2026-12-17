cmake_minimum_required(VERSION 3.22.1)
project(macvr C CXX)
set(CMAKE_CXX_STANDARD 17)

find_package(OpenXR REQUIRED CONFIG)

add_library(native_app_glue STATIC ${ANDROID_NDK}/sources/android/native_app_glue/android_native_app_glue.c)
target_include_directories(native_app_glue PUBLIC ${ANDROID_NDK}/sources/android/native_app_glue)

add_library(macvr SHARED main.cpp)
target_include_directories(macvr PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/../../../../../protocol)
target_compile_options(macvr PRIVATE -Wall -Wno-missing-field-initializers)
target_link_libraries(macvr native_app_glue OpenXR::openxr_loader android log EGL GLESv3 mediandk nativewindow aaudio)
target_link_options(macvr PRIVATE "-u" "ANativeActivity_onCreate")
