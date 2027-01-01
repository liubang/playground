FROM trinodb/trino:468

COPY --chown=trino:trino extensions/trino/plugins/ /usr/lib/trino/plugin/
RUN rm -f /usr/lib/trino/plugin/.gitkeep
