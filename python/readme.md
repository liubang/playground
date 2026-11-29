## 更新依赖文件

```bash
uv pip compile requirements_lock.txt \
    --no-deps \
    --generate-hashes \
    --python-platform x86_64-unknown-linux-gnu \
    --python-version 3.13 \
    -o requirements_lock.txt
```
