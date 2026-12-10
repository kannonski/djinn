// FFmpeg's math as djinn_libm_* (av.c), on Linux: glibc's math.h pastes
// these names into others, so they are renamed after it, not by -D.
#include <math.h>

double djinn_libm_atan(double);
float djinn_libm_atanf(float);
double djinn_libm_atan2(double, double);
float djinn_libm_atan2f(float, float);
double djinn_libm_cbrt(double);
float djinn_libm_cbrtf(float);
double djinn_libm_cos(double);
double djinn_libm_cosh(double);
double djinn_libm_exp(double);
double djinn_libm_exp2(double);
float djinn_libm_exp2f(float);
double djinn_libm_fmod(double, double);
double djinn_libm_frexp(double, int *);
double djinn_libm_hypot(double, double);
float djinn_libm_ldexpf(float, int);
double djinn_libm_log(double);
double djinn_libm_log10(double);
float djinn_libm_log2f(float);
double djinn_libm_pow(double, double);
float djinn_libm_powf(float, float);
double djinn_libm_sin(double);
float djinn_libm_sinf(float);
double djinn_libm_sinh(double);
double djinn_libm_tan(double);
double djinn_libm_tanh(double);

#define atan djinn_libm_atan
#define atanf djinn_libm_atanf
#define atan2 djinn_libm_atan2
#define atan2f djinn_libm_atan2f
#define cbrt djinn_libm_cbrt
#define cbrtf djinn_libm_cbrtf
#define cos djinn_libm_cos
#define cosh djinn_libm_cosh
#define exp djinn_libm_exp
#define exp2 djinn_libm_exp2
#define exp2f djinn_libm_exp2f
#define fmod djinn_libm_fmod
#define frexp djinn_libm_frexp
#define hypot djinn_libm_hypot
#define ldexpf djinn_libm_ldexpf
#define log djinn_libm_log
#define log10 djinn_libm_log10
#define log2f djinn_libm_log2f
#define pow djinn_libm_pow
#define powf djinn_libm_powf
#define sin djinn_libm_sin
#define sinf djinn_libm_sinf
#define sinh djinn_libm_sinh
#define tan djinn_libm_tan
#define tanh djinn_libm_tanh
