@ECHO off
SET dp0=%~dp0
SET "_prog=node"
"%_prog%"  "%dp0%\kiro-cli.mjs" %*
