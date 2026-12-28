#include <jni.h>
#include <stdint.h>
#include "_cgo_export.h"

// The service serializes start/stop. Go drains callbacks before we release
// the global reference. Retain neither a thread-local JNIEnv nor any key bytes.
static JavaVM *vm;
static jmethodID protect_id, owner_id;
static jobject active;

static JNIEnv *attach(int *detach) {
    JNIEnv *env = NULL;
    jint code = (*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6);
    *detach = code == JNI_EDETACHED;
    if (*detach && (*vm)->AttachCurrentThread(vm, &env, NULL) != JNI_OK) return NULL;
    return env;
}
static int finish(JNIEnv *env, int detach, int result, int failure) {
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        result = failure;
    }
    if (detach) (*vm)->DetachCurrentThread(vm);
    return result;
}
int protectSocket(uintptr_t handle, int fd) {
    int detach;
    JNIEnv *env = attach(&detach);
    if (!env) return 0;
    jboolean result = (*env)->CallBooleanMethod(env, (jobject)handle, protect_id, fd);
    return finish(env, detach, result, 0);
}
int ownerUid(uintptr_t handle, int protocol, void *local, int localSize, int localPort,
             void *remote, int remoteSize, int remotePort) {
    int detach;
    JNIEnv *env = attach(&detach);
    if (!env) return -1;
    if ((*env)->PushLocalFrame(env, 2) != 0) return finish(env,detach,-1,-1);
    jbyteArray l = (*env)->NewByteArray(env, localSize);
    jbyteArray r = (*env)->NewByteArray(env, remoteSize);
    jint result = -1;
    if (l && r) {
        (*env)->SetByteArrayRegion(env, l, 0, localSize, local);
        (*env)->SetByteArrayRegion(env, r, 0, remoteSize, remote);
        result = (*env)->CallIntMethod(env, (jobject)handle, owner_id, protocol, l, localPort, r, remotePort);
    }
    (*env)->PopLocalFrame(env, NULL);
    return finish(env, detach, result, -1);
}

JNIEXPORT jint JNICALL Java_com_yunxian_client_RouteEngine_startNative(
        JNIEnv *env, jobject self, jint fd, jbyteArray options, jbyteArray key,
        jbyteArray sites, jbyteArray countries) {
    if (active || (*env)->GetJavaVM(env, &vm) != JNI_OK) return 1;
    jclass type = (*env)->GetObjectClass(env, self);
    protect_id = (*env)->GetMethodID(env, type, "protectSocket", "(I)Z");
    owner_id = (*env)->GetMethodID(env, type, "ownerUid", "(I[BI[BI)I");
    if (!protect_id || !owner_id) return 1;
    jobject handle = (*env)->NewGlobalRef(env, self);
    if (!handle) return 1;
    jbyteArray arrays[] = {options,key,sites,countries};
    jbyte *ptr[4] = {NULL};
    jsize len[4] = {0};
    int code = 1;
    for (int i=0; i<4; i++) {
        len[i] = (*env)->GetArrayLength(env,arrays[i]);
        if (len[i] == 0) continue;
        ptr[i] = (*env)->GetByteArrayElements(env,arrays[i],NULL);
        if (!ptr[i]) goto cleanup;
    }
    code = yxStart((uintptr_t)handle,fd,ptr[0],len[0],ptr[1],len[1],ptr[2],len[2],ptr[3],len[3]);
cleanup:
    for (int i=0; i<4; i++) {
        if (ptr[i]) {
            if (i==1) for (int j=0;j<len[i];j++) ((volatile jbyte *)ptr[i])[j] = 0;
            (*env)->ReleaseByteArrayElements(env,arrays[i],ptr[i],JNI_ABORT);
        }
    }
    if (code) (*env)->DeleteGlobalRef(env,handle);
    else active=handle;
    return code;
}

JNIEXPORT jint JNICALL Java_com_yunxian_client_RouteEngine_healthNative(JNIEnv *env,jobject self,jint command) {
    if (!active || !(*env)->IsSameObject(env,active,self)) return -1;
    return yxHealth(command);
}

JNIEXPORT jlongArray JNICALL Java_com_yunxian_client_RouteEngine_statsNative(JNIEnv *env,jobject self,jboolean stop) {
    if (!active || !(*env)->IsSameObject(env,active,self)) return NULL;
    // Header and hit counters plus one triple per meter (router.go).
    enum { capacity = 32 + 3 * 2048 };
    int64_t stats[capacity];
    int n = stop ? yxStop(stats,capacity) : yxStats(stats,capacity);
    if (stop) {
        (*env)->DeleteGlobalRef(env,active);
        active=NULL;
    }
    if (!n) return NULL;
    jlongArray result=(*env)->NewLongArray(env,n);
    if (result) (*env)->SetLongArrayRegion(env,result,0,n,(const jlong*)stats);
    return result;
}
