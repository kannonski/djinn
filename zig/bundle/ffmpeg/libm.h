// FFmpeg's math as seyir_libm_* (av.c), on Linux: glibc's math.h pastes
// these names into others, so they are renamed after it, not by -D.
#include <math.h>

double seyir_libm_atan(double);
float seyir_libm_atanf(float);
double seyir_libm_atan2(double, double);
float seyir_libm_atan2f(float, float);
double seyir_libm_cbrt(double);
float seyir_libm_cbrtf(float);
double seyir_libm_cos(double);
double seyir_libm_cosh(double);
double seyir_libm_exp(double);
double seyir_libm_exp2(double);
float seyir_libm_exp2f(float);
double seyir_libm_fmod(double, double);
double seyir_libm_frexp(double, int *);
double seyir_libm_hypot(double, double);
float seyir_libm_ldexpf(float, int);
double seyir_libm_log(double);
double seyir_libm_log10(double);
float seyir_libm_log2f(float);
double seyir_libm_pow(double, double);
float seyir_libm_powf(float, float);
double seyir_libm_sin(double);
float seyir_libm_sinf(float);
double seyir_libm_sinh(double);
double seyir_libm_tan(double);
double seyir_libm_tanh(double);

#define atan seyir_libm_atan
#define atanf seyir_libm_atanf
#define atan2 seyir_libm_atan2
#define atan2f seyir_libm_atan2f
#define cbrt seyir_libm_cbrt
#define cbrtf seyir_libm_cbrtf
#define cos seyir_libm_cos
#define cosh seyir_libm_cosh
#define exp seyir_libm_exp
#define exp2 seyir_libm_exp2
#define exp2f seyir_libm_exp2f
#define fmod seyir_libm_fmod
#define frexp seyir_libm_frexp
#define hypot seyir_libm_hypot
#define ldexpf seyir_libm_ldexpf
#define log seyir_libm_log
#define log10 seyir_libm_log10
#define log2f seyir_libm_log2f
#define pow seyir_libm_pow
#define powf seyir_libm_powf
#define sin seyir_libm_sin
#define sinf seyir_libm_sinf
#define sinh seyir_libm_sinh
#define tan seyir_libm_tan
#define tanh seyir_libm_tanh
