@echo off
rem CC-Model-Radar scheduled-task action. Overwrites (never appends) both output
rem files each run, so disk use stays flat no matter how many days it runs.
"C:\Program Files\Python312\python.exe" P:\ClaudeCode-Setup\radar\model-radar.py --quiet --out P:\ClaudeCode-Setup\radar\model-radar-latest.txt > P:\ClaudeCode-Setup\radar\model-radar-task.log 2>&1
echo EXITCODE %ERRORLEVEL% >> P:\ClaudeCode-Setup\radar\model-radar-task.log
