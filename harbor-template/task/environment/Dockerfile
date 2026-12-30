FROM python:3.12-bookworm
COPY tools/ /opt/tools/
RUN chmod -R a+rX,a+x /opt/tools && useradd -m -s /bin/bash agent && install -d -o agent -g agent /home/agent/work /home/agent/tmp
ENV PATH=/opt/tools:/usr/local/bin:/usr/bin:/bin TMPDIR=/home/agent/tmp DISABLE_AUTOUPDATER=1 LANG=C.UTF-8 TERM=dumb
WORKDIR /home/agent/work
