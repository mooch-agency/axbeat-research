FROM python:3.12-bookworm
COPY tools/ /opt/gg/
RUN chmod -R a+rX,a+x /opt/gg && useradd -m -s /bin/bash agent && chmod 750 /home/agent
COPY --chown=agent:agent workspace/ /home/agent/run/work/
RUN mv /home/agent/run/work/bin /home/agent/run/bin && mkdir /home/agent/run/tmp && chown -R agent:agent /home/agent/run
ENV PATH=/home/agent/run/bin:/opt/gg:/usr/local/bin:/usr/bin:/bin TMPDIR=/home/agent/run/tmp TIMELEFT_FILE=/home/agent/run/deadline \
    DISABLE_AUTOUPDATER=1 FOUNDRY_DISABLE_NIGHTLY_WARNING=1 LANG=C.UTF-8 TERM=dumb
WORKDIR /home/agent/run/work
