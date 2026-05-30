/*
 * jni_core JNI_OnLoad — Android VM bootstrap.
 *
 * The JVM calls JNI_OnLoad when it dlopen()s any native .so.  We use
 * this to capture the JavaVM* without any SDL, dlsym, or user bootstrap.
 * The stored pointer is exposed to Cython via jnicore_get_vm().
 */
#include <jni.h>

static JavaVM* _jnicore_vm = NULL;

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM* vm, void* reserved) {
    _jnicore_vm = vm;
    return JNI_VERSION_1_6;
}

JavaVM* jnicore_get_vm(void) {
    return _jnicore_vm;
}
