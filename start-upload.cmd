@echo off
rem Double-click to start (or resume) the D:\ -> Google Drive upload in its own window.
rem Safe to run again after a reboot or a closed window: rclone skips files already on Drive,
rem and upload-d.ps1 refuses to start if another copy of it is already running.
title D:\ to Google Drive upload
powershell -NoProfile -NoExit -ExecutionPolicy Bypass -File "%~dp0upload-d.ps1"
