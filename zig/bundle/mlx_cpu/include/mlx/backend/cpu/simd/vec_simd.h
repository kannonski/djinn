// MLX's Simd<T, N> on GCC/Clang vector extensions, for CPUs without
// Accelerate (x86, Arm Linux): the interface of accelerate_simd.h, as wide as
// the instructions the file is compiled for (SSE/NEON 16 bytes, AVX 32,
// AVX-512 64). Functions with no vector form here run lane by lane on
// base_simd.h's.
#pragma once

#include <stdint.h>
#include <cmath>
#include <complex>
#include <cstring>
#include <limits>
#include <type_traits>
#include <utility>

#include "mlx/backend/cpu/simd/base_simd.h"

namespace mlx::core::simd {

#if defined(__AVX512F__)
inline constexpr int vec_bytes = 64;
#elif defined(__AVX__)
inline constexpr int vec_bytes = 32;
#else
inline constexpr int vec_bytes = 16;
#endif

template <typename T>
struct ScalarT {
  using v = T;
};
template <>
struct ScalarT<bool> {
  using v = int8_t;
};

// Aligned as the scalar: MLX loads and stores through casted pointers.
template <typename S, int N>
struct Vec {
  typedef S type
      __attribute__((vector_size(N * sizeof(S)), aligned(alignof(S))));
};

template <int K>
struct IntOf;
template <>
struct IntOf<1> {
  using v = int8_t;
};
template <>
struct IntOf<2> {
  using v = int16_t;
};
template <>
struct IntOf<4> {
  using v = int32_t;
};
template <>
struct IntOf<8> {
  using v = int64_t;
};

template <typename T, int N>
struct Simd {
  static constexpr int size = N;
  using scalar_t = typename ScalarT<T>::v;
  using vec = typename Vec<scalar_t, N>::type;
  using mask = typename Vec<typename IntOf<sizeof(scalar_t)>::v, N>::type;

  Simd() {}

  Simd(vec v) : value(v) {}

  template <typename U>
  Simd(Simd<U, N> other)
      : value(__builtin_convertvector(other.value, vec)) {}

  template <typename U>
  Simd(U v) : value(vec{} + static_cast<scalar_t>(v)) {}

  Simd(Simd<T, N / 2> x, Simd<T, N / 2> y) {
    std::memcpy(&value, &x, sizeof(x));
    std::memcpy(reinterpret_cast<char*>(&value) + sizeof(x), &y, sizeof(y));
  }

  T operator[](int idx) const {
    return reinterpret_cast<const T*>(&value)[idx];
  }

  T& operator[](int idx) {
    return reinterpret_cast<T*>(&value)[idx];
  }

  vec value;
};

template <typename T>
inline constexpr int vec_lanes =
    vec_bytes / int(sizeof(T)) < 16 ? vec_bytes / int(sizeof(T)) : 16;

template <>
inline constexpr int max_size<int8_t> = vec_lanes<int8_t>;
template <>
inline constexpr int max_size<int16_t> = vec_lanes<int16_t>;
template <>
inline constexpr int max_size<int> = vec_lanes<int>;
template <>
inline constexpr int max_size<int64_t> = vec_lanes<int64_t>;
template <>
inline constexpr int max_size<uint8_t> = vec_lanes<uint8_t>;
template <>
inline constexpr int max_size<uint16_t> = vec_lanes<uint16_t>;
template <>
inline constexpr int max_size<uint32_t> = vec_lanes<uint32_t>;
template <>
inline constexpr int max_size<uint64_t> = vec_lanes<uint64_t>;
template <>
inline constexpr int max_size<float> = vec_lanes<float>;
template <>
inline constexpr int max_size<double> = vec_lanes<double>;

// `m` all ones where `a` is taken, zero where `b` is.
template <typename M, typename V>
inline V bitblend(M m, V a, V b) {
  return (V)((m & (M)a) | (~m & (M)b));
}

// A comparison's lanes (all ones or zero) to bool's bytes: one byte of each
// lane, as narrowing conversions have no AVX2 instruction.
template <int N, typename M, std::size_t... I>
inline Simd<bool, N> to_bool(M m, std::index_sequence<I...>) {
  constexpr int K = sizeof(M) / N;
  typedef int8_t B __attribute__((vector_size(sizeof(M))));
  return typename Simd<bool, N>::vec(
      __builtin_shufflevector((B)m, (B)m, (int(I) * K)...));
}

template <int N, typename M>
inline Simd<bool, N> to_bool(M m) {
  if constexpr (sizeof(M) == N) {
    return typename Simd<bool, N>::vec(m);
  } else {
    return to_bool<N>(m, std::make_index_sequence<N>{});
  }
}

#define VEC_LANES(name)                             \
  template <typename T, int N>                      \
  Simd<T, N> name(Simd<T, N> v) {                   \
    Simd<T, N> out;                                 \
    for (int i = 0; i < N; ++i) {                   \
      out[i] = name(Simd<T, 1>(v[i])).value;        \
    }                                               \
    return out;                                     \
  }

VEC_LANES(acos)
VEC_LANES(acosh)
VEC_LANES(asin)
VEC_LANES(asinh)
VEC_LANES(atan)
VEC_LANES(atanh)
VEC_LANES(cosh)
VEC_LANES(expm1)
VEC_LANES(log)
VEC_LANES(log2)
VEC_LANES(log10)
VEC_LANES(log1p)
VEC_LANES(sinh)
VEC_LANES(tan)
VEC_LANES(tanh)
VEC_LANES(clz)

// Loops the compiler turns into vector instructions.
#define VEC_LOOP(name, f)                           \
  template <typename T, int N>                      \
  Simd<T, N> name(Simd<T, N> v) {                   \
    Simd<T, N> out;                                 \
    for (int i = 0; i < N; ++i) {                   \
      out.value[i] = f(v.value[i]);                 \
    }                                               \
    return out;                                     \
  }

template <typename T, int N>
Simd<T, N> floor(Simd<T, N> v) {
  if constexpr (std::is_same_v<T, float>) {
    // Truncate, step down where that rounded up; |v| >= 2^23 is whole already.
    typedef int32_t I __attribute__((vector_size(N * 4)));
    auto t = __builtin_convertvector(__builtin_convertvector(v.value, I), typename Simd<T, N>::vec);
    auto f = t - (typename Simd<T, N>::vec)((I)(t > v.value) & (I)(typename Simd<T, N>::vec{} + 1.0f));
    f = bitblend((I)(f == 0), v.value * 0.0f, f);
    return bitblend((I)(v.value < 8388608.0f) & (I)(v.value > -8388608.0f), f, v.value);
  } else {
    Simd<T, N> out;
    for (int i = 0; i < N; ++i) {
      out.value[i] = std::floor(v.value[i]);
    }
    return out;
  }
}
VEC_LOOP(ceil, std::ceil)
VEC_LOOP(rint, std::rint)
VEC_LOOP(sqrt, std::sqrt)

template <typename T, int N>
Simd<T, N> abs(Simd<T, N> v) {
  using M = typename Simd<T, N>::mask;
  if constexpr (std::is_unsigned_v<T> || std::is_same_v<T, bool>) {
    return v;
  } else if constexpr (std::is_floating_point_v<T>) {
    using S = typename IntOf<sizeof(T)>::v;
    return Simd<T, N>((typename Simd<T, N>::vec)((M)v.value & (M{} + std::numeric_limits<S>::max())));
  } else {
    return Simd<T, N>(bitblend((M)(v.value < 0), -v.value, v.value));
  }
}

template <typename T, int N>
Simd<T, N> rsqrt(Simd<T, N> v) {
  return Simd<T, N>(typename Simd<T, N>::vec(typename Simd<T, N>::scalar_t(1) / sqrt(v).value));
}

template <typename T, int N>
Simd<T, N> recip(Simd<T, N> v) {
  return Simd<T, N>(typename Simd<T, N>::vec(typename Simd<T, N>::scalar_t(1) / v.value));
}

template <typename T, int N>
Simd<T, N> operator-(Simd<T, N> v) {
  return Simd<T, N>(typename Simd<T, N>::vec(-v.value));
}

template <typename T, int N>
Simd<T, N> operator~(Simd<T, N> v) {
  return Simd<T, N>(typename Simd<T, N>::vec(~v.value));
}

template <typename T, int N>
Simd<bool, N> isnan(Simd<T, N> v) {
  return to_bool<N>(v.value != v.value);
}

template <typename T, int N>
Simd<bool, N> operator!(Simd<T, N> v) {
  return to_bool<N>(v.value == 0);
}

#define VEC_BINARY(OP)                                                     \
  template <typename T, typename U, int N>                                 \
  Simd<T, N> operator OP(Simd<T, N> x, U y) {                              \
    using S = typename Simd<T, N>::scalar_t;                               \
    return Simd<T, N>(typename Simd<T, N>::vec(x.value OP static_cast<S>(y))); \
  }                                                                        \
  template <typename T1, typename T2, int N>                               \
  Simd<T2, N> operator OP(T1 x, Simd<T2, N> y) {                           \
    using S = typename Simd<T2, N>::scalar_t;                              \
    return Simd<T2, N>(typename Simd<T2, N>::vec(static_cast<S>(x) OP y.value)); \
  }                                                                        \
  template <typename T1, typename T2, int N>                               \
  Simd<T1, N> operator OP(Simd<T1, N> x, Simd<T2, N> y) {                  \
    return Simd<T1, N>(                                                    \
        typename Simd<T1, N>::vec(x.value OP Simd<T1, N>(y).value));       \
  }

VEC_BINARY(+)
VEC_BINARY(-)
VEC_BINARY(/)
VEC_BINARY(*)
VEC_BINARY(<<)
VEC_BINARY(>>)
VEC_BINARY(|)
VEC_BINARY(^)
VEC_BINARY(&)

#define VEC_LOGICAL(OP, BOP)                                                \
  template <typename T, typename U, int N>                                  \
  Simd<T, N> operator OP(Simd<T, N> x, U y) {                               \
    return __builtin_convertvector(                                         \
        (x.value != 0) BOP (Simd<T, N>(y).value != 0), typename Simd<T, N>::vec); \
  }                                                                         \
  template <typename T1, typename T2, int N>                                \
  Simd<T2, N> operator OP(T1 x, Simd<T2, N> y) {                            \
    return __builtin_convertvector(                                         \
        (Simd<T2, N>(x).value != 0) BOP (y.value != 0), typename Simd<T2, N>::vec); \
  }                                                                         \
  template <typename T1, typename T2, int N>                                \
  Simd<T1, N> operator OP(Simd<T1, N> x, Simd<T2, N> y) {                   \
    return __builtin_convertvector(                                         \
        (x.value != 0) BOP (Simd<T1, N>(y).value != 0), typename Simd<T1, N>::vec); \
  }

VEC_LOGICAL(&&, &)
VEC_LOGICAL(||, |)

#define VEC_COMPARISON(OP)                                         \
  template <int N, typename T, typename U>                         \
  Simd<bool, N> operator OP(Simd<T, N> a, U b) {                   \
    using S = typename Simd<T, N>::scalar_t;                       \
    return to_bool<N>(a.value OP static_cast<S>(b));               \
  }                                                                \
  template <int N, typename T, typename U>                         \
  Simd<bool, N> operator OP(T a, Simd<U, N> b) {                   \
    using S = typename Simd<U, N>::scalar_t;                       \
    return to_bool<N>(static_cast<S>(a) OP b.value);               \
  }                                                                \
  template <int N, typename T1, typename T2>                       \
  Simd<bool, N> operator OP(Simd<T1, N> a, Simd<T2, N> b) {        \
    return to_bool<N>(a.value OP Simd<T1, N>(b).value);            \
  }

VEC_COMPARISON(>)
VEC_COMPARISON(<)
VEC_COMPARISON(>=)
VEC_COMPARISON(<=)
VEC_COMPARISON(==)
VEC_COMPARISON(!=)

// bool's bytes to lanes of K bytes, each byte repeated (shuffles, not
// conversions, for the same reason as to_bool).
template <typename M, int N, std::size_t... I>
inline M from_bool(Simd<bool, N> b, std::index_sequence<I...>) {
  constexpr int K = sizeof(M) / N;
  typedef int8_t B __attribute__((vector_size(N)));
  B v = (B)b.value;
  return (M)__builtin_shufflevector(v, v, int(I / K)...);
}

template <typename MaskT, typename T1, typename T2, int N>
Simd<T1, N> select(Simd<MaskT, N> mask, Simd<T1, N> x, Simd<T2, N> y) {
  static_assert(std::is_same_v<MaskT, bool>);
  using M = typename Simd<T1, N>::mask;
  M m;
  if constexpr (sizeof(M) == N) {
    m = (M)mask.value;
  } else {
    m = from_bool<M>(mask, std::make_index_sequence<sizeof(M)>{});
  }
  m = m != 0;
  return Simd<T1, N>(bitblend(m, x.value, Simd<T1, N>(y).value));
}

template <typename T, int N>
Simd<T, N> maximum(Simd<T, N> a, Simd<T, N> b) {
  auto out = Simd<T, N>(bitblend(
      typename Simd<T, N>::mask(a.value > b.value), a.value, b.value));
  if constexpr (!std::is_integral_v<T>) {
    out = select(isnan(b), b, select(isnan(a), a, out));
  }
  return out;
}

template <typename T, int N>
Simd<T, N> minimum(Simd<T, N> a, Simd<T, N> b) {
  auto out = Simd<T, N>(bitblend(
      typename Simd<T, N>::mask(a.value < b.value), a.value, b.value));
  if constexpr (!std::is_integral_v<T>) {
    out = select(isnan(b), b, select(isnan(a), a, out));
  }
  return out;
}

#define VEC_LANES2(name)                                      \
  template <typename T, int N>                                \
  Simd<T, N> name##_lanes(Simd<T, N> a, Simd<T, N> b) {       \
    Simd<T, N> out;                                           \
    for (int i = 0; i < N; ++i) {                             \
      out[i] = name(Simd<T, 1>(a[i]), Simd<T, 1>(b[i])).value; \
    }                                                         \
    return out;                                               \
  }

VEC_LANES2(divide)
VEC_LANES2(floor_divide)
VEC_LANES2(remainder)
VEC_LANES2(pow)
VEC_LANES2(atan2)

template <typename T, int N>
Simd<T, N> divide(Simd<T, N> a, Simd<T, N> b) {
  if constexpr (std::is_integral_v<T>) {
    return divide_lanes(a, b);
  } else {
    return a / b;
  }
}

template <typename T, int N>
Simd<T, N> floor_divide(Simd<T, N> a, Simd<T, N> b) {
  if constexpr (std::is_integral_v<T>) {
    return floor_divide_lanes(a, b);
  } else {
    return floor(a / b);
  }
}

template <typename T, int N>
Simd<T, N> remainder(Simd<T, N> a, Simd<T, N> b) {
  return remainder_lanes(a, b);
}

template <typename T, int N>
Simd<T, N> pow(Simd<T, N> base, Simd<T, N> exp) {
  return pow_lanes(base, exp);
}

template <typename T, int N>
Simd<T, N> atan2(Simd<T, N> a, Simd<T, N> b) {
  return atan2_lanes(a, b);
}

template <typename T, int N>
Simd<T, N> clamp(Simd<T, N> v, Simd<T, N> min, Simd<T, N> max) {
  return minimum(maximum(v, min), max);
}

template <typename T, typename U, int N>
Simd<T, N> fma(Simd<T, N> x, Simd<T, N> y, U z) {
  return Simd<T, N>(
      typename Simd<T, N>::vec(x.value * y.value + Simd<T, N>(z).value));
}


// math.h's float exp and erf, the same arithmetic with masks kept as wide
// lanes: going through bool's bytes is most of their cost on AVX2.
template <int N>
inline typename Simd<float, N>::vec exp_f32(typename Simd<float, N>::vec x0) {
  using V = typename Simd<float, N>::vec;
  typedef int32_t I __attribute__((vector_size(N * 4)));
  typedef uint32_t U __attribute__((vector_size(N * 4)));
  V x = x0 * 1.442695f;
  V ipart = floor(Simd<float, N>(V(x + 0.5f))).value;
  V f = x - ipart;
  V p = V{} + 1.535336188319500e-4f;
  p = p * f + 1.339887440266574e-3f;
  p = p * f + 9.618437357674640e-3f;
  p = p * f + 5.550332471162809e-2f;
  p = p * f + 2.402264791363012e-1f;
  p = p * f + 6.931472028550421e-1f;
  p = p * f + 1.000000000000000f;
  U ibits = (U)(ipart + 12582912.0f);
  U epart = (ibits + (127u - 0x4B400000u)) << 23;
  V r = (V)epart * p;
  r = bitblend((I)(x0 != x0), x0, r);
  r = bitblend((I)(x0 > 88.0f), V{} + std::numeric_limits<float>::infinity(), r);
  return bitblend((I)(x0 < -88.0f), V{}, r);
}

template <int N, std::enable_if_t<(N > 1), int> = 0>
Simd<float, N> exp(Simd<float, N> in) {
  return exp_f32<N>(in.value);
}

template <int N, std::enable_if_t<(N > 1), int> = 0>
Simd<float, N> erf(Simd<float, N> x) {
  using V = typename Simd<float, N>::vec;
  typedef int32_t I __attribute__((vector_size(N * 4)));
  V v = x.value;
  V a = (V)((I)v & 0x7fffffff);
  V t = 1.0f / (0.3275911f * a + 1.0f);
  V r = 1.061405429f * t + -1.453152027f;
  r = r * t + 1.421413741f;
  r = r * t + -0.284496736f;
  r = r * t + 0.254829592f;
  V e = -exp_f32<N>(-v * v);
  V res = (e * t) * r + 1.0f;
  return bitblend((I)(v > 0), res, -res);
}

// Reductions

template <typename T, int N>
bool all(Simd<T, N> x) {
  for (int i = 0; i < N; ++i) {
    if (x.value[i] == 0) {
      return false;
    }
  }
  return true;
}

template <typename T, int N>
bool any(Simd<T, N> x) {
  for (int i = 0; i < N; ++i) {
    if (x.value[i] != 0) {
      return true;
    }
  }
  return false;
}

template <typename T, int N>
T sum(Simd<T, N> x) {
  T out = x[0];
  for (int i = 1; i < N; ++i) {
    out += x[i];
  }
  return out;
}

template <typename T, int N>
T max(Simd<T, N> x) {
  T out = x[0];
  for (int i = 1; i < N; ++i) {
    out = x[i] > out ? x[i] : out;
  }
  return out;
}

template <typename T, int N>
T min(Simd<T, N> x) {
  T out = x[0];
  for (int i = 1; i < N; ++i) {
    out = x[i] < out ? x[i] : out;
  }
  return out;
}

template <typename T, int N>
T prod(Simd<T, N> x) {
  T out = x[0];
  for (int i = 1; i < N; ++i) {
    out *= x[i];
  }
  return out;
}

} // namespace mlx::core::simd
