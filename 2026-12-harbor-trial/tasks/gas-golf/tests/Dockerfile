FROM python:3.12-bookworm
COPY tools/ /opt/gg/
COPY . /tests/
RUN rm -rf /tests/tools && chmod -R a+rX,a+x /opt/gg
ENV PATH=/opt/gg:/usr/local/bin:/usr/bin:/bin GG_SOLC=/opt/gg/solc
