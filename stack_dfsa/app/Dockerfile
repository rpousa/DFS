# offload-bench: Python 3.13 with numpy, ONNX Runtime and Pillow, and the YOLOX models
# (Megvii, Apache-2.0) in /models. The code itself is mounted from the repo (./app:/app),
# so a git pull and a container restart update it without rebuilding the image.
FROM python:3.13-slim
ENV OMP_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1 MKL_NUM_THREADS=1 PYTHONUNBUFFERED=1 \
    OFFLOAD_MODEL=/models/yolox_s.onnx OFFLOAD_IMAGE=/models/dog.jpg
RUN pip install --no-cache-dir numpy==2.5.3 onnxruntime==1.29.0 pillow==12.3.0
RUN mkdir -p /models && python3 -c "\
import hashlib, urllib.request; \
base = 'https://github.com/Megvii-BaseDetection/YOLOX/releases/download/0.1.1rc0/'; \
files = {'yolox_nano.onnx': (base, 'c789161ed43c8269fcd4e67c67eeeb4e80c622da2eb296a20bc6007bd18a0b7d'), \
         'yolox_tiny.onnx': (base, '427cc366d34e27ff7a03e2899b5e3671425c262ea2291f88bb942bc1cc70b0f7'), \
         'yolox_s.onnx':    (base, 'c5c2d13e59ae883e6af3b45daea64af4833a4951c92d116ec270d9ddbe998063'), \
         'dog.jpg': ('https://raw.githubusercontent.com/Megvii-BaseDetection/YOLOX/main/assets/', '5a9522051c3cec2bbd2f6323fccba32e8fbf3ddcc2b3e2fd46b04c720bc6f866')}; \
[urllib.request.urlretrieve(u + f, '/models/' + f) for f, (u, h) in files.items()]; \
bad = [f for f, (u, h) in files.items() if hashlib.sha256(open('/models/' + f, 'rb').read()).hexdigest() != h]; \
assert not bad, bad; print('models ok')"
COPY offload_bench.py /app/offload_bench.py
WORKDIR /app
CMD ["python3", "/app/offload_bench.py", "serve", "--port", "5555"]
