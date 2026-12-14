#!/bin/bash

# Shell script which is executed in case of an update (if this plugin is already
# installed on the system). This script is executed *AFTER* postinstall.sh and
# restores what preupgrade.sh saved. Use with caution and remember, that all systems may be
# different!
#
# Exit code must be 0 if executed successfull. 
# Exit code 1 gives a warning but continues installation.
# Exit code 2 cancels installation.
#
# Will be executed as user "loxberry".
#
# You can use all vars from /etc/environment in this script.
#
# We add 5 additional arguments when executing this script:
# command <TEMPFOLDER> <NAME> <FOLDER> <VERSION> <BASEFOLDER>
#
# For logging, print to STDOUT. You can use the following tags for showing
# different colorized information during plugin installation:
#
# <OK> This was ok!"
# <INFO> This is just for your information."
# <WARNING> This is a warning!"
# <ERROR> This is an error!"
# <FAIL> This is a fail!"

# To use important variables from command line use the following code:
COMMAND=$0    # Zero argument is shell command
PTEMPDIR=$1   # First argument is temp folder during install
PSHNAME=$2    # Second argument is Plugin-Name for scipts etc.
PDIR=$3       # Third argument is Plugin installation folder
PVERSION=$4   # Forth argument is Plugin version
#LBHOMEDIR=$5 # Comes from /etc/environment now. Fifth argument is
              # Base folder of LoxBerry
PTEMPPATH=$6  # Sixth argument is full temp path during install (see also $1)

# Combine them with /etc/environment
PCGI=$LBPCGI/$PDIR
PHTML=$LBPHTML/$PDIR
PTEMPL=$LBPTEMPL/$PDIR
PDATA=$LBPDATA/$PDIR
PLOG=$LBPLOG/$PDIR # Note! This is stored on a Ramdisk now!
PCONFIG=$LBPCONFIG/$PDIR
PSBIN=$LBPSBIN/$PDIR
PBIN=$LBPBIN/$PDIR

# -------- Restore settings and data saved by preupgrade.sh --------
BACKUP="/tmp/${PTEMPDIR:-ekz_plugin}_upgrade"
if [ -d "$BACKUP/data" ] && [ -n "$(ls -A "$BACKUP/data" 2>/dev/null)" ]; then
  mkdir -p "$PDATA"
  if cp -a "$BACKUP/data/." "$PDATA/"; then
    echo "<OK> Restored plugin data (settings, EKZ sign-in, stored tariffs) to $PDATA"
  else
    echo "<ERROR> Restoring $PDATA from $BACKUP/data failed. The backup is left in place."
    exit 1
  fi
  # Keep secrets readable for the loxberry user only
  for f in "$PDATA/ekz_config.json" "$PDATA/tokens.json"; do
    [ -f "$f" ] && chmod 0640 "$f"
  done
  rm -rf "$BACKUP"
else
  echo "<WARNING> No backup found in $BACKUP/data - settings start from the defaults."
fi

# -------- Re-create the fetch schedule (cron wrapper) from the restored settings --------
if [ -f "$PBIN/update_cron.pl" ]; then
  perl "$PBIN/update_cron.pl" || echo "<WARNING> Fetch schedule not restored - open Settings and press Save."
fi

exit 0
