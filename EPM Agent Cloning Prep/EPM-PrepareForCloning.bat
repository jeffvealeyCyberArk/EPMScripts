@echo off
setlocal enabledelayedexpansion

:: EPM Agent Cloning Preparation Script
:: Based on the CyberArk EPM manual cloning process.
:: Run on the reference machine BEFORE capturing the image.

echo =====================================
echo EPM Agent Cloning Preparation Script
echo =====================================
echo.

:: ---- Administrator check -------------------------------------------------
net session >nul 2>&1
if %errorLevel% neq 0 (
    echo This script requires administrator privileges.
    echo Elevating to administrator...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

:: ---- Paths ---------------------------------------------------------------
set "EPM_AGENT_PATH=C:\Program Files\CyberArk\Endpoint Privilege Manager\Agent"
set "VF_AGENT_EXE=%EPM_AGENT_PATH%\vf_agent.exe"
set "REG_KEY=HKLM\SOFTWARE\Viewfinity\Agent"
set "BACKUP_DIR=%~dp0"
set "FAILED=0"

if not exist "%VF_AGENT_EXE%" (
    echo ERROR: EPM agent not found at: %VF_AGENT_EXE%
    pause
    exit /b 1
)
echo EPM agent found at: %VF_AGENT_EXE%
echo.

:: ---- Step 1: Self defense ------------------------------------------------
echo =====================================
echo Step 1: Shutdown Agent Self Defense
echo =====================================
echo Obtain a secure token from:
echo https://docs.cyberark.com/epm/latest/en/content/policies/protecting%%20agents.htm#Bypassagentprotection
echo If self-defense is already disabled, press ENTER to skip.
echo.

set "RETRY_ATTEMPT=0"
set "MAX_ATTEMPTS=3"
set "TOKEN_SKIPPED=0"
set "NO_SKIP=0"

:TokenRetryLoop
set "SECURE_TOKEN="
set /p "SECURE_TOKEN=Enter the secure token (or press ENTER to skip): "
if "!SECURE_TOKEN!"=="" (
    if "!NO_SKIP!"=="1" (
        echo ERROR: A token is required - self-defense is blocking the agent.
        pause
        exit /b 1
    )
    echo Skipping - assuming self-defense is already disabled.
    set "TOKEN_SKIPPED=1"
    goto TokenComplete
)

set /a RETRY_ATTEMPT+=1
echo Attempt !RETRY_ATTEMPT! of !MAX_ATTEMPTS!: Disabling agent self-defense...
"%VF_AGENT_EXE%" -UseToken !SECURE_TOKEN!
if !errorLevel! equ 0 (
    echo Agent self-defense disabled successfully.
    goto TokenComplete
)
if !RETRY_ATTEMPT! lss !MAX_ATTEMPTS! (
    echo ERROR: Failed to disable self-defense. Check the token and try again.
    echo.
    goto TokenRetryLoop
)
echo ERROR: Failed to disable self-defense after !MAX_ATTEMPTS! attempts.
pause
exit /b 1

:TokenComplete
set "SECURE_TOKEN="
echo.

:: ---- Step 2: Stop services -----------------------------------------------
echo =====================================
echo Step 2: Stop Agent Services
echo =====================================
"%VF_AGENT_EXE%" -StopPasServ
if !errorLevel! neq 0 echo WARNING: Failed to stop PasServ service.
"%VF_AGENT_EXE%" -StopServ
if !errorLevel! neq 0 echo WARNING: Failed to stop main agent service ^(it may already be stopped^).

:: Give the services a moment to release handles on files/registry
timeout /t 5 /nobreak >nul
echo.

:: ---- Step 3: Trace folder and policy file --------------------------------
echo =====================================
echo Step 3: Remove Trace Folder Contents and Policy File
echo =====================================
set "TRACE_PATH=%EPM_AGENT_PATH%\Trace"
set "CONFIG_FILE=%EPM_AGENT_PATH%\Config\vf_policies.xml"

if exist "%TRACE_PATH%" (
    del /f /q "%TRACE_PATH%\*.*" 2>nul
    for /d %%d in ("%TRACE_PATH%\*") do rd /s /q "%%d" 2>nul
    echo Trace folder contents removed.
) else (
    echo WARNING: Trace folder not found at: %TRACE_PATH%
)

if not exist "%CONFIG_FILE%" (
    echo WARNING: Policy file not found at: %CONFIG_FILE%
    goto PolicyDone
)

set "DEL_TRY=0"
:PolicyDelRetry
set /a DEL_TRY+=1
del /f /q "%CONFIG_FILE%"
if not exist "%CONFIG_FILE%" (
    echo Policy file removed.
    goto PolicyDone
)
if !DEL_TRY! lss 3 (
    echo Delete failed, retrying in 5 seconds ^(attempt !DEL_TRY! of 3^)...
    timeout /t 5 /nobreak >nul
    goto PolicyDelRetry
)
if "!TOKEN_SKIPPED!"=="1" (
    echo.
    echo Could not delete the policy file even though the token step was skipped.
    echo Self-defense is probably still enabled. A token is now required.
    echo.
    set "TOKEN_SKIPPED=0"
    set "NO_SKIP=1"
    set "RETRY_ATTEMPT=0"
    goto TokenRetryLoop
)
echo ERROR: Could not delete %CONFIG_FILE%
echo        Most likely causes: agent self-defense is still enabled, or an
echo        agent process still has the file open. Agent processes running:
tasklist /fi "imagename eq vf_*"
echo        File attributes and permissions:
attrib "%CONFIG_FILE%"
icacls "%CONFIG_FILE%"
set "FAILED=1"

:PolicyDone
echo.

:: ---- Step 4: Registry cleanup --------------------------------------------
echo =====================================
echo Step 4: Registry Cleanup
echo =====================================

:: Check both the 64-bit view and the 32-bit (WOW6432Node) view, and match any
:: value whose name looks like Agent-ID / AgentID / Agent_ID / Agent ID.
set "FOUND_ANY=0"
for %%V in (64 32) do (
    set "KEY_PRESENT=0"
    reg query "%REG_KEY%" /reg:%%V >nul 2>&1 && set "KEY_PRESENT=1"
    if "!KEY_PRESENT!"=="1" (
        echo.
        echo [%%V-bit view] Values currently under %REG_KEY%:
        reg query "%REG_KEY%" /reg:%%V

        for /f "tokens=1,2,*" %%A in ('reg query "%REG_KEY%" /reg:%%V ^| findstr /i /r /c:"^ *Agent[-_ ]*ID  *REG_"') do (
            set "FOUND_ANY=1"
            set "BACKUP_FILE=%BACKUP_DIR%AgentID-backup-%%V-%COMPUTERNAME%.txt"
            echo Backing up %%A = %%C to !BACKUP_FILE!
            echo %%A=%%C> "!BACKUP_FILE!"

            reg delete "%REG_KEY%" /v "%%A" /f /reg:%%V
            if !errorLevel! neq 0 (
                echo ERROR: Failed to delete %%A in the %%V-bit view.
                echo        Self-defense may still be active or the key is locked.
                set "FAILED=1"
            )
        )

        :: Verify the value is really gone
        reg query "%REG_KEY%" /reg:%%V 2>nul | findstr /i /r /c:"^ *Agent[-_ ]*ID  *REG_" >nul
        if !errorLevel! equ 0 (
            echo ERROR: An Agent-ID value is STILL present in the %%V-bit view.
            set "FAILED=1"
        )
    ) else (
        echo [%%V-bit view] Key not present: %REG_KEY%
    )
)

if "!FOUND_ANY!"=="0" (
    echo.
    echo NOTE: No AgentID value was found in either registry view.
    echo       This is expected if it was already removed by an earlier run.
    echo       If this machine has never been prepared, review the values listed
    echo       above - the agent may store its ID under a different name.
)
echo.

:: ---- Summary -------------------------------------------------------------
echo =====================================
if "!FAILED!"=="0" (
    echo EPM Agent Cloning Preparation Complete
    echo =====================================
    echo - Agent services stopped
    echo - Trace folder contents and policy file removed
    echo - Agent-ID removed from registry ^(backup saved next to this script^)
    echo.
    echo The system is ready for imaging/cloning. DO NOT restart the EPM agent
    echo services before capturing the image.
) else (
    echo EPM Agent Cloning Preparation FINISHED WITH ERRORS
    echo =====================================
    echo Review the messages above. Do NOT image this machine until fixed.
)
echo.
pause
exit /b !FAILED!
