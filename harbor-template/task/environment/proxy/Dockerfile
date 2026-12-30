FROM python:3.12-bookworm
COPY *.py /proxy/
CMD ["sh", "-c", "if [ -n \"$FAKE\" ]; then python3 /proxy/fake_api.py & fi; exec python3 /proxy/proxy.py"]
