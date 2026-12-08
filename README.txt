BASEMENT SPEED LOGGER
=====================

Tests your broadband about once an hour, keeps every result, and draws them
on a page you can open any time: Speed Report.html.

SETTING IT UP (once)
1. Before unzipping: right-click the zip > Properties > tick "Unblock" > OK.
   (Stops Windows warning about the files because they came from the internet.)
2. Unzip the folder somewhere it can stay, for example Documents.
   The tests save their results in this folder, so don't move or delete it.
3. Double-click Install.cmd and click Yes when Windows asks.
   The first test runs straight away (about 20 seconds) and the report opens.

That's it. From then on a test runs every hour in the background, with no
window popping up, even when nobody is signed in. The PC needs to be on and
awake: tests are skipped while it's asleep or off.

IT TESTS WHEREVER THIS PC IS
The results are for this PC's connection. To measure the basement, run it on
a PC or laptop that sits in the basement.

THE FILES
  Speed Report.html    the charts and summary. Open it any time; refresh to update.
  speedlog.csv         every result. Opens in Excel.
  Run test now.cmd     one test straight away, then opens the report.
  Uninstall.cmd        stops the hourly tests. Your results are kept.
  SpeedLog.ps1         the script that does the work.
  errors.log           only appears if something goes wrong.

WHAT EACH TEST DOES
1. Checks the PC can reach the router (the eero or Virgin hub).
2. Measures ping, then downloads and uploads data using Cloudflare's speed
   test servers, over 4 connections for about 8 seconds each way.
3. If the connection is down, it waits 30 seconds and checks again, then
   records whether the router or the internet was the part that failed.

A test uses roughly 250 to 350 MB of data on a 200 to 300 Mbps line.
Virgin Media broadband has no data cap, so this doesn't matter there.

PHONE ALERTS
Setting up gives you a topic name such as decs-speed-ab12cd34ef56. Install
the free ntfy app on your phone, tap + and subscribe to that topic. You'll get:
  - a message when the connection comes back after a drop, saying when it
    went and whether it was the broadband line or the Wi-Fi
  - a message if three tests in a row are under the target speed
  - a short summary on Sunday evenings
The topic is also in settings.json and at the bottom of the report. It's a
random name so nobody else stumbles on it; the alerts only contain speeds.
To set up without alerts, run Install with -NoAlerts (see the last section).

FOR VIRGIN MEDIA
On the report, the "Copy summary for Virgin Media" button copies a plain
text summary of speeds and dropouts for the range you have selected, ready
to paste into a webchat or email.

CHANGING THE TARGET OR HOW OFTEN IT RUNS
The target is 200 to 300 Mbps and the test runs every 60 minutes. To change
either, open PowerShell in this folder and run, for example:
  powershell -ExecutionPolicy Bypass -File .\SpeedLog.ps1 -Install -EveryMinutes 120 -TargetLow 150 -TargetHigh 250
