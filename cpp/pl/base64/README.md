# Base64

`fastpybase64` is a Python binding; its C++ Base64 engine is
[`simdutf`](https://github.com/simdutf/simdutf). This package exposes that engine
through a small C++ wrapper.

```bash
bazel test //cpp/pl/base64:base64_test
bazel run //cpp/pl/base64:demo
```

The decoder is forgiving, following simdutf's WHATWG Base64 behavior: whitespace
is ignored, padding is optional, and both standard and URL-safe alphabets are
accepted.
