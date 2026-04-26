FROM mcr.microsoft.com/powershell:latest

WORKDIR /app
COPY . /app

CMD ["pwsh", "-NoLogo", "-NoProfile", "-File", "/app/bot.ps1"]
