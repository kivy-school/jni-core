# cython: language_level=3
"""jni_core runtime — Android implementation.

On Android the JVM is the host process.  We bootstrap the JavaVM* once on
first use by calling jnius.get_jni_java_vm() (pyjnius is loaded by Java before
Python starts in every p4a app) which directly returns the JavaVM*.
No SDL2, no dlsym, no user bootstrap required.
"""
from cpython.bytes cimport PyBytes_AsString
from libc.string   cimport strlen

from jni_core.jni       cimport (
    JNIEnv, JavaVM,
    jboolean, jint, jsize,
    jobject, jclass, jstring, jthrowable,
    jmethodID, jfieldID,
    JNI_OK, JNI_EDETACHED, JNI_VERSION_1_6,
)
from jni_core._dispatch cimport (
    jnicore_get_env_from_sdl,
    jnicore_GetJavaVM,
    jnicore_AttachCurrentThread,
    jnicore_GetEnv,
    jnicore_FindClass,
    jnicore_NewGlobalRef,
    jnicore_DeleteGlobalRef,
    jnicore_DeleteLocalRef,
    jnicore_GetMethodID,
    jnicore_GetStaticMethodID,
    jnicore_GetFieldID,
    jnicore_GetStaticFieldID,
    jnicore_ExceptionCheck,
    jnicore_ExceptionOccurred,
    jnicore_ExceptionDescribe,
    jnicore_ExceptionClear,
    jnicore_NewStringUTF,
    jnicore_GetStringUTFChars,
    jnicore_ReleaseStringUTFChars,
    jnicore_GetStringUTFLength,
)

cdef extern from "dlfcn.h":
    pass  # included by _jni_dispatch.h — kept so downstream patches don't break

# Cached JavaVM* — bootstrapped once from SDL2 on first get_env() call.
cdef JavaVM* _cached_vm = NULL


# ---------------------------------------------------------------------------
# JVM bootstrap — SDL2 is loaded by Java into the app's linker namespace
# before Python starts, so dlsym(RTLD_DEFAULT, "SDL_AndroidGetJNIEnv") finds
# it from any Python extension .so in the same namespace.
# No pyjnius, no user bootstrap required.
# ---------------------------------------------------------------------------

cdef JNIEnv* get_env() except NULL:
    global _cached_vm
    cdef JNIEnv* boot_env
    cdef JNIEnv* env
    cdef jint rc
    if _cached_vm == NULL:
        boot_env = jnicore_get_env_from_sdl()
        if boot_env == NULL:
            raise RuntimeError(
                "SDL_AndroidGetJNIEnv not found in process. "
                "Is SDL2 loaded? (jni_core requires a p4a/SDL2 environment)"
            )
        rc = jnicore_GetJavaVM(boot_env, &_cached_vm)
        if rc != JNI_OK or _cached_vm == NULL:
            _cached_vm = NULL
            raise RuntimeError(
                "GetJavaVM from SDL2 env failed (rc=%d)." % rc
            )
    env = NULL
    rc = jnicore_GetEnv(_cached_vm, &env, JNI_VERSION_1_6)
    if rc == JNI_OK and env != NULL:
        return env
    if rc == JNI_EDETACHED:
        rc = jnicore_AttachCurrentThread(_cached_vm, &env, NULL)
        if rc == JNI_OK and env != NULL:
            return env
    raise RuntimeError("Could not obtain JNIEnv for current thread (rc=%d)." % rc)


cpdef object py_get_env():
    """Python-visible JNIEnv getter. Returns the raw pointer as an int."""
    cdef JNIEnv* env = get_env()
    return <unsigned long long><void*>env



# ---------------------------------------------------------------------------
# Exceptions
# ---------------------------------------------------------------------------

cdef int check_jni_exc(JNIEnv* env) except -1:
    if not jnicore_ExceptionCheck(env):
        return 0
    jnicore_ExceptionDescribe(env)
    jnicore_ExceptionClear(env)
    from jni_core import JavaException
    raise JavaException("Java exception (see stderr for details)")


# ---------------------------------------------------------------------------
# JavaObject base
# ---------------------------------------------------------------------------

cdef class JavaObject:
    """Base for every generated wrapper. Owns a JNI global reference."""

    def __cinit__(self):
        self._handle = NULL
        self._env = NULL

    def __dealloc__(self):
        if self._handle != NULL and self._env != NULL:
            jnicore_DeleteGlobalRef(self._env, self._handle)
        self._handle = NULL
        self._env = NULL

    cdef void _adopt_local(self, JNIEnv* env, jobject local) except *:
        if local == NULL:
            raise RuntimeError("Refusing to wrap a NULL jobject.")
        cdef jobject g = jnicore_NewGlobalRef(env, local)
        jnicore_DeleteLocalRef(env, local)
        if g == NULL:
            raise RuntimeError("NewGlobalRef returned NULL.")
        if self._handle != NULL and self._env != NULL:
            jnicore_DeleteGlobalRef(self._env, self._handle)
        self._handle = g
        self._env = env

    cdef void _adopt_global(self, JNIEnv* env, jobject global_ref) except *:
        if global_ref == NULL:
            raise RuntimeError("Refusing to wrap a NULL global jobject.")
        if self._handle != NULL and self._env != NULL:
            jnicore_DeleteGlobalRef(self._env, self._handle)
        self._handle = global_ref
        self._env = env

    cpdef bint is_null(self):
        return self._handle == NULL


# ---------------------------------------------------------------------------
# String conversion
# ---------------------------------------------------------------------------

cdef jstring j_str(JNIEnv* env, object value) except? NULL:
    if value is None:
        return NULL
    cdef bytes b = value.encode("utf-8") if isinstance(value, str) else bytes(value)
    cdef const char* raw = PyBytes_AsString(b)
    cdef jstring out = jnicore_NewStringUTF(env, raw)
    if out == NULL:
        check_jni_exc(env)
        raise RuntimeError("NewStringUTF returned NULL.")
    return out


cdef object py_str(JNIEnv* env, jstring value):
    if value == NULL:
        return None
    cdef const char* utf = jnicore_GetStringUTFChars(env, value, NULL)
    if utf == NULL:
        check_jni_exc(env)
        raise RuntimeError("GetStringUTFChars returned NULL.")
    try:
        return (<bytes>utf[:strlen(utf)]).decode("utf-8")
    finally:
        jnicore_ReleaseStringUTFChars(env, value, utf)


# ---------------------------------------------------------------------------
# Class & ID lookup
# ---------------------------------------------------------------------------

cdef jclass find_class(JNIEnv* env, const char* name) except NULL:
    cdef jclass c = jnicore_FindClass(env, name)
    if c == NULL:
        check_jni_exc(env)
        raise RuntimeError("FindClass(%s) returned NULL." % name.decode("ascii", "replace"))
    return c


cdef jclass find_class_global(JNIEnv* env, const char* name) except NULL:
    cdef jclass local = find_class(env, name)
    cdef jclass g = <jclass>jnicore_NewGlobalRef(env, local)
    jnicore_DeleteLocalRef(env, local)
    if g == NULL:
        raise RuntimeError("NewGlobalRef(class %s) returned NULL." % name.decode("ascii", "replace"))
    return g


cdef jmethodID get_method_id(JNIEnv* env, jclass c, const char* n, const char* sig) except NULL:
    cdef jmethodID m = jnicore_GetMethodID(env, c, n, sig)
    if m == NULL:
        check_jni_exc(env)
        raise RuntimeError("GetMethodID(%s%s) failed." % (n.decode("ascii", "replace"), sig.decode("ascii", "replace")))
    return m


cdef jmethodID get_static_method_id(JNIEnv* env, jclass c, const char* n, const char* sig) except NULL:
    cdef jmethodID m = jnicore_GetStaticMethodID(env, c, n, sig)
    if m == NULL:
        check_jni_exc(env)
        raise RuntimeError("GetStaticMethodID(%s%s) failed." % (n.decode("ascii", "replace"), sig.decode("ascii", "replace")))
    return m


cdef jfieldID get_field_id(JNIEnv* env, jclass c, const char* n, const char* sig) except NULL:
    cdef jfieldID f = jnicore_GetFieldID(env, c, n, sig)
    if f == NULL:
        check_jni_exc(env)
        raise RuntimeError("GetFieldID(%s %s) failed." % (n.decode("ascii", "replace"), sig.decode("ascii", "replace")))
    return f


cdef jfieldID get_static_field_id(JNIEnv* env, jclass c, const char* n, const char* sig) except NULL:
    cdef jfieldID f = jnicore_GetStaticFieldID(env, c, n, sig)
    if f == NULL:
        check_jni_exc(env)
        raise RuntimeError("GetStaticFieldID(%s %s) failed." % (n.decode("ascii", "replace"), sig.decode("ascii", "replace")))
    return f
