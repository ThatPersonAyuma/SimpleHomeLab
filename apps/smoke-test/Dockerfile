FROM python:3.12-alpine
WORKDIR /app
COPY server.py /app/server.py
RUN adduser -D -H -u 10001 appuser
USER appuser
EXPOSE 8000
CMD ["python3", "/app/server.py"]
