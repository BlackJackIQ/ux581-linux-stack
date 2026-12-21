/*
 * Headless OpenGL 4.6 Core (GBM + EGL on /dev/dri/renderD128) PGO trainer for Mesa (iris + NIR + GLSL).
 * Zero windows popped up; exercises exact GNOME Shell / WebRender / GTK4 / compute hot paths on Intel UHD 630.
 * Build: cc -O2 mesa-pgo-bench.c -o mesa-pgo-bench -lEGL -lGL -lgbm -lm
 */
#define _GNU_SOURCE
#define GL_GLEXT_PROTOTYPES
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GL/gl.h>
#include <GL/glext.h>
#include <fcntl.h>
#include <gbm.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static GLuint compile_shader(GLenum type, const char *src) {
    GLuint s = glCreateShader(type);
    glShaderSource(s, 1, &src, NULL);
    glCompileShader(s);
    GLint ok = 0;
    glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[1024];
        glGetShaderInfoLog(s, sizeof(log), NULL, log);
        fprintf(stderr, "shader compile error: %s\n", log);
        exit(2);
    }
    return s;
}

static GLuint link_program(const char *vs, const char *fs) {
    GLuint v = compile_shader(GL_VERTEX_SHADER, vs);
    GLuint f = compile_shader(GL_FRAGMENT_SHADER, fs);
    GLuint p = glCreateProgram();
    glAttachShader(p, v);
    glAttachShader(p, f);
    glLinkProgram(p);
    GLint ok = 0;
    glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (!ok) {
        char log[1024];
        glGetProgramInfoLog(p, sizeof(log), NULL, log);
        fprintf(stderr, "program link error: %s\n", log);
        exit(3);
    }
    glDeleteShader(v);
    glDeleteShader(f);
    return p;
}

static GLuint link_compute(const char *cs) {
    GLuint c = compile_shader(GL_COMPUTE_SHADER, cs);
    GLuint p = glCreateProgram();
    glAttachShader(p, c);
    glLinkProgram(p);
    GLint ok = 0;
    glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (!ok) {
        char log[1024];
        glGetProgramInfoLog(p, sizeof(log), NULL, log);
        fprintf(stderr, "compute link error: %s\n", log);
        exit(4);
    }
    glDeleteShader(c);
    return p;
}

static const char *VS_QUAD =
    "#version 450 core\n"
    "layout(location=0) in vec2 aPos;\n"
    "layout(location=1) in vec2 aUv;\n"
    "uniform vec4 uRect;\n"
    "out vec2 vUv;\n"
    "void main() {\n"
    "  vUv = aUv;\n"
    "  vec2 p = aPos * uRect.zw + uRect.xy;\n"
    "  gl_Position = vec4(p, 0.0, 1.0);\n"
    "}\n";

static const char *FS_UI_SDF =
    "#version 450 core\n"
    "in vec2 vUv;\n"
    "uniform float uTime;\n"
    "uniform vec4 uColor;\n"
    "out vec4 FragColor;\n"
    "float sdRoundBox(vec2 p, vec2 b, float r) {\n"
    "  vec2 q = abs(p) - b + r;\n"
    "  return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;\n"
    "}\n"
    "void main() {\n"
    "  vec2 p = (vUv - 0.5) * 2.0;\n"
    "  float d = sdRoundBox(p, vec2(0.82, 0.72), 0.16);\n"
    "  float aa = smoothstep(0.015, -0.015, d);\n"
    "  float sh = exp(-max(d, 0.0) * 9.0) * 0.45;\n"
    "  vec3 grad = mix(uColor.rgb, uColor.gbr, 0.5 + 0.5 * sin(uTime + vUv.x * 3.14));\n"
    "  vec3 col = mix(vec3(0.04, 0.05, 0.08), grad, aa) + sh * vec3(0.2, 0.1, 0.05);\n"
    "  FragColor = vec4(col, clamp(aa + sh, 0.0, 1.0) * uColor.a);\n"
    "}\n";

static const char *FS_BLUR =
    "#version 450 core\n"
    "in vec2 vUv;\n"
    "uniform sampler2D uTex;\n"
    "uniform vec2 uDir;\n"
    "out vec4 FragColor;\n"
    "void main() {\n"
    "  const float w[5] = float[](0.227027, 0.1945946, 0.1216216, 0.054054, 0.016216);\n"
    "  vec4 acc = texture(uTex, vUv) * w[0];\n"
    "  for (int i = 1; i < 5; ++i) {\n"
    "    vec2 off = uDir * float(i);\n"
    "    acc += texture(uTex, vUv + off) * w[i];\n"
    "    acc += texture(uTex, vUv - off) * w[i];\n"
    "  }\n"
    "  FragColor = acc;\n"
    "}\n";

static const char *FS_TEX_GAMMA =
    "#version 450 core\n"
    "in vec2 vUv;\n"
    "uniform sampler2D uTex;\n"
    "uniform float uTime;\n"
    "out vec4 FragColor;\n"
    "void main() {\n"
    "  vec2 uv = vUv + 0.01 * vec2(sin(uTime + vUv.y * 8.0), cos(uTime + vUv.x * 8.0));\n"
    "  vec4 c = texture(uTex, uv);\n"
    "  vec3 lin = pow(max(c.rgb, 0.0001), vec3(2.2));\n"
    "  vec3 srgb = pow(lin * 1.05, vec3(1.0 / 2.2));\n"
    "  FragColor = vec4(srgb, c.a);\n"
    "}\n";

static const char *VS_INST =
    "#version 450 core\n"
    "layout(location=0) in vec2 aPos;\n"
    "layout(location=1) in vec2 aUv;\n"
    "uniform float uTime;\n"
    "out vec3 vNorm;\n"
    "out vec2 vUv;\n"
    "void main() {\n"
    "  float id = float(gl_InstanceID);\n"
    "  float a = uTime * 0.7 + id * 0.43;\n"
    "  mat2 R = mat2(cos(a), -sin(a), sin(a), cos(a));\n"
    "  vec2 pos = R * (aPos * 0.12) + vec2(mod(id, 8.0) * 0.22 - 0.77, floor(id / 8.0) * 0.22 - 0.77);\n"
    "  vNorm = normalize(vec3(pos, 0.65));\n"
    "  vUv = aUv;\n"
    "  gl_Position = vec4(pos, 0.1 * sin(id + uTime), 1.0);\n"
    "}\n";

static const char *FS_LIT =
    "#version 450 core\n"
    "in vec3 vNorm;\n"
    "in vec2 vUv;\n"
    "uniform vec3 uLight;\n"
    "out vec4 FragColor;\n"
    "void main() {\n"
    "  vec3 N = normalize(vNorm);\n"
    "  vec3 L = normalize(uLight);\n"
    "  vec3 H = normalize(L + vec3(0.0, 0.0, 1.0));\n"
    "  float diff = max(dot(N, L), 0.0);\n"
    "  float spec = pow(max(dot(N, H), 0.0), 32.0);\n"
    "  vec3 base = vec3(0.18 + 0.6 * vUv.x, 0.35 + 0.4 * vUv.y, 0.75);\n"
    "  FragColor = vec4(base * (0.2 + 0.8 * diff) + vec3(spec * 0.5), 0.85);\n"
    "}\n";

static const char *CS_WORK =
    "#version 450 core\n"
    "layout(local_size_x = 16, local_size_y = 16) in;\n"
    "layout(std430, binding = 0) buffer Buf { float data[]; };\n"
    "shared float tile[256];\n"
    "void main() {\n"
    "  uint idx = gl_GlobalInvocationID.y * 256u + gl_GlobalInvocationID.x;\n"
    "  uint lid = gl_LocalInvocationIndex;\n"
    "  float v = data[idx];\n"
    "  tile[lid] = sin(v) * cos(v) + 0.25 * v;\n"
    "  barrier();\n"
    "  data[idx] = 0.5 * (tile[lid] + tile[(lid + 1u) & 255u]);\n"
    "}\n";

int main(void) {
    int drm_fd = open("/dev/dri/by-path/pci-0000:00:02.0-render", O_RDWR | O_CLOEXEC);
    if (drm_fd < 0) {
        drm_fd = open("/dev/dri/renderD128", O_RDWR | O_CLOEXEC);
    }
    struct gbm_device *gbm = NULL;
    EGLDisplay dpy = EGL_NO_DISPLAY;
    EGLint maj = 0, min = 0;

    PFNEGLGETPLATFORMDISPLAYEXTPROC get_plat_dpy =
        (PFNEGLGETPLATFORMDISPLAYEXTPROC)eglGetProcAddress("eglGetPlatformDisplayEXT");

    if (drm_fd >= 0) {
        gbm = gbm_create_device(drm_fd);
        if (gbm && get_plat_dpy) {
            dpy = get_plat_dpy(EGL_PLATFORM_GBM_KHR, gbm, NULL);
            if (dpy != EGL_NO_DISPLAY && !eglInitialize(dpy, &maj, &min)) {
                dpy = EGL_NO_DISPLAY;
                gbm_device_destroy(gbm);
                gbm = NULL;
            }
        }
    }
    if (dpy == EGL_NO_DISPLAY && get_plat_dpy) {
        dpy = get_plat_dpy(EGL_PLATFORM_SURFACELESS_MESA, EGL_DEFAULT_DISPLAY, NULL);
        if (dpy != EGL_NO_DISPLAY && !eglInitialize(dpy, &maj, &min)) {
            dpy = EGL_NO_DISPLAY;
        }
    }
    if (dpy == EGL_NO_DISPLAY) {
        dpy = eglGetDisplay(EGL_DEFAULT_DISPLAY);
        if (dpy == EGL_NO_DISPLAY || !eglInitialize(dpy, &maj, &min)) {
            fprintf(stderr, "eglInitialize failed (err=0x%x)\n", eglGetError());
            return 1;
        }
    }
    if (!eglBindAPI(EGL_OPENGL_API)) {
        fprintf(stderr, "eglBindAPI(OPENGL) failed\n");
        return 1;
    }
    static const EGLint cfg_attrs[] = {
        EGL_RENDERABLE_TYPE, EGL_OPENGL_BIT,
        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
        EGL_NONE
    };
    EGLConfig cfg = NULL;
    EGLint ncfg = 0;
    if (!eglChooseConfig(dpy, cfg_attrs, &cfg, 1, &ncfg) || ncfg < 1) {
        fprintf(stderr, "eglChooseConfig failed\n");
        return 1;
    }
    static const EGLint ctx_attrs[] = {
        EGL_CONTEXT_MAJOR_VERSION, 4,
        EGL_CONTEXT_MINOR_VERSION, 5,
        EGL_CONTEXT_OPENGL_PROFILE_MASK, EGL_CONTEXT_OPENGL_CORE_PROFILE_BIT,
        EGL_NONE
    };
    EGLContext ctx = eglCreateContext(dpy, cfg, EGL_NO_CONTEXT, ctx_attrs);
    if (ctx == EGL_NO_CONTEXT || !eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, ctx)) {
        fprintf(stderr, "eglCreateContext/MakeCurrent failed (err=0x%x)\n", eglGetError());
        return 1;
    }

    const char *renderer = (const char *)glGetString(GL_RENDERER);
    const char *version = (const char *)glGetString(GL_VERSION);
    printf("mesa-pgo-bench: renderer=%s | version=%s\n",
           renderer ? renderer : "?", version ? version : "?");

    GLuint p_ui = link_program(VS_QUAD, FS_UI_SDF);
    GLuint p_blur = link_program(VS_QUAD, FS_BLUR);
    GLuint p_tex = link_program(VS_QUAD, FS_TEX_GAMMA);
    GLuint p_lit = link_program(VS_INST, FS_LIT);
    GLuint p_cs = link_compute(CS_WORK);

    const int W = 1280, H = 720;
    GLuint fbo[2], tex[2], depth_rb;
    glGenFramebuffers(2, fbo);
    glGenTextures(2, tex);
    glGenRenderbuffers(1, &depth_rb);
    glBindRenderbuffer(GL_RENDERBUFFER, depth_rb);
    glRenderbufferStorage(GL_RENDERBUFFER, GL_DEPTH_COMPONENT24, W, H);

    unsigned char *init_px = malloc((size_t)W * H * 4);
    if (!init_px) { fprintf(stderr, "OOM init_px\n"); return 1; }
    for (int i = 0; i < W * H; ++i) {
        init_px[i * 4 + 0] = (unsigned char)((i * 3) & 255);
        init_px[i * 4 + 1] = (unsigned char)((i * 7) & 255);
        init_px[i * 4 + 2] = (unsigned char)((i * 11) & 255);
        init_px[i * 4 + 3] = 255;
    }
    for (int i = 0; i < 2; ++i) {
        glBindTexture(GL_TEXTURE_2D, tex[i]);
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, W, H, 0, GL_RGBA, GL_UNSIGNED_BYTE, init_px);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR_MIPMAP_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        glGenerateMipmap(GL_TEXTURE_2D);
        glBindFramebuffer(GL_FRAMEBUFFER, fbo[i]);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex[i], 0);
        if (i == 0) {
            glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_RENDERBUFFER, depth_rb);
        }
    }
    free(init_px);

    static const float quad[] = {
        -1.f, -1.f, 0.f, 0.f,
         1.f, -1.f, 1.f, 0.f,
         1.f,  1.f, 1.f, 1.f,
        -1.f, -1.f, 0.f, 0.f,
         1.f,  1.f, 1.f, 1.f,
        -1.f,  1.f, 0.f, 1.f,
    };
    GLuint vao, vbo, ssbo;
    glGenVertexArrays(1, &vao);
    glGenBuffers(1, &vbo);
    glBindVertexArray(vao);
    glBindBuffer(GL_ARRAY_BUFFER, vbo);
    glBufferData(GL_ARRAY_BUFFER, sizeof(quad), quad, GL_STATIC_DRAW);
    glEnableVertexAttribArray(0);
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 4 * sizeof(float), (void *)0);
    glEnableVertexAttribArray(1);
    glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 4 * sizeof(float), (void *)(2 * sizeof(float)));

    const size_t n_floats = 256 * 256;
    float *cs_init = malloc(n_floats * sizeof(float));
    if (!cs_init) { fprintf(stderr, "OOM cs_init\n"); return 1; }
    for (size_t i = 0; i < n_floats; ++i) cs_init[i] = (float)(i & 1023) * 0.005f;
    glGenBuffers(1, &ssbo);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, ssbo);
    glBufferData(GL_SHADER_STORAGE_BUFFER, n_floats * sizeof(float), cs_init, GL_DYNAMIC_COPY);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, ssbo);
    free(cs_init);

    unsigned char sub_patch[128 * 128 * 4];
    memset(sub_patch, 0xA5, sizeof(sub_patch));

    glViewport(0, 0, W, H);
    glEnable(GL_BLEND);
    glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);

    for (int f = 0; f < 100; ++f) {
        float t = (float)f * 0.08f;

        /* Pass A: layered SDF UI + instanced 3D quads into FBO 0 */
        glBindFramebuffer(GL_FRAMEBUFFER, fbo[0]);
        glEnable(GL_DEPTH_TEST);
        glClearColor(0.06f, 0.07f, 0.10f, 1.0f);
        glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT);

        glUseProgram(p_ui);
        glUniform1f(glGetUniformLocation(p_ui, "uTime"), t);
        for (int k = 0; k < 8; ++k) {
            float sx = 0.25f + 0.08f * (float)(k % 4);
            float sy = 0.22f + 0.07f * (float)(k / 4);
            float ox = -0.6f + 0.35f * (float)(k % 4);
            float oy = -0.4f + 0.55f * (float)(k / 4);
            glUniform4f(glGetUniformLocation(p_ui, "uRect"), ox, oy, sx, sy);
            glUniform4f(glGetUniformLocation(p_ui, "uColor"), 0.95f, 0.45f, 0.15f + 0.08f * k, 0.85f);
            glDrawArrays(GL_TRIANGLES, 0, 6);
        }

        glUseProgram(p_lit);
        glUniform1f(glGetUniformLocation(p_lit, "uTime"), t);
        glUniform3f(glGetUniformLocation(p_lit, "uLight"), cosf(t), sinf(t), 1.2f);
        glDrawArraysInstanced(GL_TRIANGLES, 0, 6, 48);

        /* Periodic texture sub-upload + mipmap regen (browser tile upload path) */
        if ((f & 7) == 0) {
            glBindTexture(GL_TEXTURE_2D, tex[0]);
            glTexSubImage2D(GL_TEXTURE_2D, 0, (f * 13) % (W - 128), (f * 7) % (H - 128),
                            128, 128, GL_RGBA, GL_UNSIGNED_BYTE, sub_patch);
            glGenerateMipmap(GL_TEXTURE_2D);
        }

        /* Pass B: Gaussian blur FBO 0 -> FBO 1 */
        glDisable(GL_DEPTH_TEST);
        glBindFramebuffer(GL_FRAMEBUFFER, fbo[1]);
        glUseProgram(p_blur);
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, tex[0]);
        glUniform1i(glGetUniformLocation(p_blur, "uTex"), 0);
        glUniform4f(glGetUniformLocation(p_blur, "uRect"), 0.f, 0.f, 1.f, 1.f);
        glUniform2f(glGetUniformLocation(p_blur, "uDir"), 1.5f / (float)W, 0.0f);
        glDrawArrays(GL_TRIANGLES, 0, 6);

        /* Pass C: sRGB/gamma composite FBO 1 -> FBO 0 with scissor */
        glBindFramebuffer(GL_FRAMEBUFFER, fbo[0]);
        glEnable(GL_SCISSOR_TEST);
        glScissor(32, 32, W - 64, H - 64);
        glUseProgram(p_tex);
        glBindTexture(GL_TEXTURE_2D, tex[1]);
        glUniform1i(glGetUniformLocation(p_tex, "uTex"), 0);
        glUniform4f(glGetUniformLocation(p_tex, "uRect"), 0.f, 0.f, 1.f, 1.f);
        glUniform1f(glGetUniformLocation(p_tex, "uTime"), t);
        glDrawArrays(GL_TRIANGLES, 0, 6);
        glDisable(GL_SCISSOR_TEST);

        /* Pass D: Compute shader dispatch */
        if ((f & 3) == 0) {
            glUseProgram(p_cs);
            glDispatchCompute(16, 16, 1);
            glMemoryBarrier(GL_SHADER_STORAGE_BARRIER_BIT);
        }
    }

    glFinish();
    unsigned char px[4] = {0};
    glBindFramebuffer(GL_FRAMEBUFFER, fbo[0]);
    glReadPixels(W / 2, H / 2, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
    printf("mesa-pgo-bench: OK (center_px=%u,%u,%u,%u)\n", px[0], px[1], px[2], px[3]);

    glDeleteProgram(p_ui);
    glDeleteProgram(p_blur);
    glDeleteProgram(p_tex);
    glDeleteProgram(p_lit);
    glDeleteProgram(p_cs);
    glDeleteBuffers(1, &ssbo);
    glDeleteBuffers(1, &vbo);
    glDeleteVertexArrays(1, &vao);
    glDeleteRenderbuffers(1, &depth_rb);
    glDeleteTextures(2, tex);
    glDeleteFramebuffers(2, fbo);
    eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    eglDestroyContext(dpy, ctx);
    eglTerminate(dpy);
    if (gbm) gbm_device_destroy(gbm);
    if (drm_fd >= 0) close(drm_fd);
    return 0;
}
