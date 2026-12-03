#!/bin/bash
set -ex
set -o pipefail

## resolve folder of this script, following all symlinks,
## http://stackoverflow.com/questions/59895/can-a-bash-script-tell-what-directory-its-stored-in
SCRIPT_SOURCE="${BASH_SOURCE[0]}"
while [ -h "$SCRIPT_SOURCE" ]; do # resolve $SOURCE until the file is no longer a symlink
  LIBCQA_SCRIPT_DIR="$( cd -P "$( dirname "$SCRIPT_SOURCE" )" && pwd )"
  SCRIPT_SOURCE="$(readlink "$SCRIPT_SOURCE")"
  # if $SOURCE was a relative symlink, we need to resolve it relative to the path where the symlink file was located
  [[ $SCRIPT_SOURCE != /* ]] && SCRIPT_SOURCE="$LIBCQA_SCRIPT_DIR/$SCRIPT_SOURCE"
done
readonly LIBCQA_SCRIPT_DIR="$( cd -P "$( dirname "$SCRIPT_SOURCE" )" && pwd )"

if [[ x${WORKSPACE} == x ]]; then
  export WORKSPACE=/mnt/workspace
fi

function parseArguments() {
  for a in "$@"
  do
    case $a in
      --jdk=*)
        ARG_JDK="${a#*=}"
      ;;
      --report-dir=*)
        ARG_REPORT_DIR="${a#*=}"
      ;;
      *)
        echo "Unrecognized argument: '$a'" >&2
        exit 1
      ;;
    esac
  done
}

# Convert Quay.io container image references to v2 API URL format for validation
function convertQuayRefToV2Url() {
  ORIGINAL_URL="$1"
  if [[ "$ORIGINAL_URL" == *"quay.io"* ]] && [[ "$ORIGINAL_URL" != *"/v2/"* ]]; then
    # Parse: quay.io/repo/path/image@sha256:digest
    # Convert to: https://quay.io/v2/repo/path/image/manifests/sha256:digest
    QUAY_REPO=$(echo "$ORIGINAL_URL" | sed 's|quay.io/||' | sed 's|@.*||')
    QUAY_DIGEST=$(echo "$ORIGINAL_URL" | grep -oP '@\K.*')
    echo "https://quay.io/v2/${QUAY_REPO}/manifests/${QUAY_DIGEST}"
  else
    echo "$ORIGINAL_URL"
  fi
}


function processArguments() {
  if [[ -z $ARG_JDK ]] ; then
    echo "JDK image was not specified" >&2
    exit 1
  fi
  PROCESSED_URL=$(convertQuayRefToV2Url "$ARG_JDK")
  # I am not 100% sure this is the best approach. It may be enough that the command does not fail without needing the exact return value.
  # I am running this to ensure the string passed in as the image repo actually exisits.
  HTTP_STATUS=$(curl --silent -f -I -k $PROCESSED_URL |grep -E "^HTTP" | awk -F " " '{print $2}')
  
  # Check for valid HTTP status codes, suggesting the JDK image exists.
  if [[ "$HTTP_STATUS" == "302" ]] || [[ "$HTTP_STATUS" == "200" ]]
  then
    echo "OpenJDK Container Image found."
    JDK_CONTAINER_IMAGE=$ARG_JDK
  else
    echo "OpenJDK Container Image not found on Brew. Check that image exists."
    echo "Failed Image: $ARG_JDK"
    if [ "$REMOTE_NORMAL_CONTAINER" = "true" ] ; then
      echo "using directly $ARG_JDK"
      FORCED_ARG_HASH="${ARG_JDK}"
    else
      exit 1
    fi
  fi

  if [[ -z $ARG_REPORT_DIR ]] ; then
    echo "Report dir was not specified" >&2
    exit 1
  else
    readonly REPORT_DIR="$( readlink -m "$ARG_REPORT_DIR" )"
    mkdir -p "$REPORT_DIR"
  fi

  readonly REPORT_FILE="$REPORT_DIR/report.txt"
  readonly CONTAINERQA_PROPERTIES="$REPORT_DIR/../containerQa.properties"
}

function archiveMetadataFiles() {
  echo "Archive the Repository Metadata files."
  echo "Workspace folder is: ${WORKSPACE}"
  cp -r ${WORKSPACE}/rpms-metadata $REPORT_DIR/../rpms_metadata
}

function pretest() {
  SKIPPED="!skipped! s2i is linux on selcted platforms only for now !skipped!"
  SKIPPED2="!skipped! no local maven !skipped!"
  SKIPPED3="!skipped! broken right now !skipped!"
  SKIPPED4="!skipped! jre only testing does not support this feature."
  SKIPPED44="!skipped! jdk only testing does not support this feature."
  SKIPPED5="!skipped! reproducers security now must be enabled by OTOOL_RUN_SECURITY_REPRODUCERS=true"
  SKIPPED6="!skipped! rhel 7 based images do not support this functionality."
  SKIPPED7="!skipped! rhel 7 Os version of Podman does not support this functionality."
  SKIPPED8="!skipped! Skipping FIPS algorithms/providers tests."
  SKIPPED9='!skipped! No sudo on system'
  SKIPPED10='!skipped! mount do not work'
  SKIPPED11='!skipped! Skipping runtime compilation on 8 and 11'
  export DISPLAY=:0
  if [ "x$OTOOL_CONTAINER_RUNTIME" = "x" ] ; then
    export PD_PROVIDER=podman
  else
    export PD_PROVIDER=$OTOOL_CONTAINER_RUNTIME
  fi
  prepareUserSession
  if [ `uname -m` == "s390x" ] ; then
    DISABLE_LABEL="--security-opt label=disable"
  else
    DISABLE_LABEL=""
  fi
}

function setup() {
  pretest
  getHashFromImageId
}

# With the addition of a JRE Runtime container we should not run for full jdk features like
# Maven, S2i, Javac.
function skipIfJreExecution() {
  # maybe replace OTOOL_jresdk with check on javac command?
  if [ "$OTOOL_jresdk" == "jre"  ] ; then
      echo "$SKIPPED4"
    exit
  fi
}

function skipIfJdkExecution() {
  # maybe replace OTOOL_jresdk with check on javac command?
  if [ "$OTOOL_jresdk" == "jdk"  ] ; then
      echo "$SKIPPED44"
    exit
  fi
}

# Use this flag to skip tests when executing on a Rhel 7 host. In some cases backend container
# functionality the tests are looking for is not available in that version.
function skipIfRhel7Execution() {
  if [ "$OTOOL_BUILD_OS" == "el.7z"  ] ; then
      echo "$SKIPPED6"
    exit
  fi
}

function skipIfRhel7OsExecution() {
  if [ "$OTOOL_OS" == "el.7z"  ] ; then
      echo "$SKIPPED7"
    exit
  fi
}

#
# Create a user session, so podman/cgropus2 works properly.
# This solves problems like: "sd-bus call: Interactive authentication required"
#
# 1496-STEP 5/8: RUN chown -R 1001:0 /tmp/src
# 1497:error running container: from /usr/bin/crun creating container for [/bin/sh -c chown -R 1001:0 /tmp/src]: sd-bus call: Interactive authentication required.: Permission denied
# 1498-: exit status 1
# 1499:time="2025-06-25T13:14:21Z" level=error msg="did not get container create message from subprocess: EOF"
#
# See https://www.redhat.com/en/blog/sudo-rootless-podman
# See https://github.com/containers/podman/issues/19556
#
function prepareUserSession() {
  if [[ -z $PD_PROVIDER ]]; then
    echo "prepareUserSession: No PD_PROVIDER set"
  else
    echo "$PD_PROVIDER version:"
    $PD_PROVIDER --version
  fi
  echo "prepareUserSession for user \"$USER\""
  loginctl enable-linger $USER || echo "prepareUserSession: FAILED"
  echo "prepareUserSession: DBUS_SESSION_BUS_ADDRESS: \"$DBUS_SESSION_BUS_ADDRESS\" "
  echo "prepareUserSession: XDG_RUNTIME_DIR         : \"$XDG_RUNTIME_DIR\" "
}

## setUser: Check which OS version of container we are testing. Based on this, assign
##          the user for validation and further testing (s2i builds).
function setUser() {
  if [ ! "x$OVERWRITE_USER" == x ] ; then
    export USERNAME="$OVERWRITE_USER"
    return
  fi
  if $PD_PROVIDER inspect $HASH --format "{{.Labels.name}}" | grep -e 'ubi9' -e 'rhel9' -e 'ubi10' -e 'rhel10' ; then
      export USERNAME='default'
  else
      export USERNAME='jboss'
  fi
  echo "Username to test is: \"$USERNAME\""
}

function podmanVersion() {
  $PD_PROVIDER --version
}

function cleanRuntimeImages() {
  set +e
   $PD_PROVIDER rmi -af
  set -e
}

function cleanContainerQaPropertiesFile() {
  true > $CONTAINERQA_PROPERTIES
}

function getHashFromImageId() {
  if [ -z "${FORCED_ARG_HASH}" ] ; then
    HASH=`$PD_PROVIDER inspect $JDK_CONTAINER_IMAGE --format "{{.Id}}"`
  else
    HASH="${FORCED_ARG_HASH}"
  fi
  echo "The Image under test's ID is: $HASH"
}

function pullImage() {
   if [[ "x$PD_PROVIDER" == "xpodman" ]]; then
       $PD_PROVIDER pull --tls-verify=false $JDK_CONTAINER_IMAGE
   else
       $PD_PROVIDER pull $JDK_CONTAINER_IMAGE
   fi
}

function checkImage() {
   skipIfRhel7OsExecution
   IMG_DIGEST=`$PD_PROVIDER inspect $HASH --format "{{.Digest}}"`
   SOURCE_OF_TRUTH=`basename $TEST_DIGEST |sed "s/.*@//"`

   test $IMG_DIGEST = $SOURCE_OF_TRUTH
}

function buildFileWithHash() {
  grep -e $HASH $1
  $PD_PROVIDER build -f $1
}

function runOnBaseDir() {
  $PD_PROVIDER run -i $DISABLE_LABEL $HASH "$@"
}

function runOnBaseDirOtherUser() {
  $PD_PROVIDER run -i $DISABLE_LABEL -u 12324 $HASH "$@"
}

function runOnBaseDirBash() {
  $PD_PROVIDER run -i $DISABLE_LABEL $HASH bash -c "$1"
}

function runOnBaseDirBashWithMount() {
  local d=$(mktemp -d)
  cp -r $LIBCQA_SCRIPT_DIR/*.java "${d}"
  chmod 777 "${d}"
  ls -ld ${d}
  local r=0
  ${2} $PD_PROVIDER run $DISABLE_LABEL -v="${d}:/testsDir:Z" -i "$HASH" bash -c "${1}" || r=$?
  rm -rf "${d}"
  return $r
}

function runOnBaseDirBashOtherUser() {
  $PD_PROVIDER run $DISABLE_LABEL -i -u 12324 $HASH bash -c "$1"
}

function runOnBaseDirBashRootUser() {
  $PD_PROVIDER run $DISABLE_LABEL -i -u root $HASH bash -c "$1"
}

function lsLUsrLibJvm() {
  runOnBaseDir  ls -l /usr/lib/jvm
}

function duItemsInUsrLibJvm() {
  runOnBaseDirBash "for x in \$(find  /usr/lib/jvm/  -maxdepth 1 -mindepth 1); do  du -s \$x ; done"
}

function duLItemsInUsrLibJvm() {
  runOnBaseDirBash "for x in \$(find  /usr/lib/jvm/  -maxdepth 1 -mindepth 1); do  du -sL \$x ; done"
}

function lsUsrLibJvm() {
  runOnBaseDir  ls -1 /usr/lib/jvm
}

function findRealFilesInUsrLibJvm() {
  skipIfJreExecution
  runOnBaseDir  find /usr/lib/jvm -type f
}

function imgOs() {
  runOnBaseDir  cat /etc/redhat-release
}

function imgHost() {
  runOnBaseDir uname -a # its an host!-)
}

function alternativesJava() {
  runOnBaseDir  alternatives --display java
}

function alternativesJavac() {
  skipIfJreExecution
  runOnBaseDir  alternatives --display javac
}

function javaVer() {
  runOnBaseDir  java -version
}

function javacVer() {
  skipIfJreExecution
  runOnBaseDir  javac -version
}

function whoAmI() {
  runOnBaseDir  whoami
}

function rpmQa() {
  runOnBaseDir   rpm -qa
}

function rpmQaSelected() {
  if [ "$OTOOL_jresdk" == "jre"  ] ; then
      echo "JRE Runtime Check for selected rpms"
      runOnBaseDir   rpm -qa | grep -e fribidi -e sqlite -e libarchive -e java- -e dotnet
  else
      echo "Full OpenJDK Check for selected rpms"
      runOnBaseDir   rpm -qa | grep -e fribidi -e sqlite -e libarchive -e prometheus -e snakeyaml -e java- -e dotnet
  fi  
  
}

function getOldLog() {
  ls $(dirname $(dirname $REPORT_FILE))/$1*/report.txt
}

function getOsOldLog() {
  getOldLog 010_os.sh
}

function getImageMajorFromOldLog() {
  cat `getOsOldLog` | grep -v -e "^+"  | sed "s/\..*//g" | sed "s/[^0-9]\+//g"
 }

function getImageOsFromOldLog() {
  if cat `getOsOldLog` | grep -v -e "^+"  | grep -iq Fedora ; then
    echo "fedora"
  else
    echo "rhel"
  fi
}

function shouldBeCollection() {
  if [ `getImageOsFromOldLog` = "rhel" -a `getImageMajorFromOldLog` -eq "7" ] ; then
    echo "yes"
  else
    echo "no"
  fi
}

function getMavenVersion() {
  runOnBaseDir ls -l /etc/scl/conf/
  runOnBaseDir ls /etc/scl/conf/
}

function mavenCollectionVersion() {
  if [ `shouldBeCollection` == yes ] ; then
    getMavenVersion
  else
    echo "no_maven_collection"
  fi
}

function getMavenVersionOldLog() {
  getOldLog 030_mavenCollectionVersion.sh
}

# https://issues.redhat.com/browse/OPENJDK-921
# Confirm the images do not include the depricated Maven repo
function checkMavenRepoDefaults() {
  skipIfRhel7Execution  # No plan to change the rhel 7 images.

  # For the jre images, ensure there is no ~/.m2/settings.xml file
  # For the jdk images, ensure there is no repo maven.repository.redhat.com/techpreview/all
  if [ "$OTOOL_jresdk" == "jre"  ] ; then
    runOnBaseDir [ ! -f .m2/settings.xml ]
  else  #JDK
    [[ `runOnBaseDir cat .m2/settings.xml` != *maven.repository.redhat.com/techpreview/all* ]]
  fi
}

function frontTrim() {
 sed "s/^\s\+//g"
}

function superTrim() {
 sed ':a;N;$!ba;s/\n/ /g' | sed "s/\\s//g"
}

function cleanBashOutputs() {
  grep -v -e "^+"  -e "^-" -e "^total"
}

function getMavenVersionFromOldLog() {
  cat `getMavenVersionOldLog` | grep -v -e "^+"  | tail -n 1 | superTrim
 }

function sclEnable() {
  echo " scl enable `getMavenVersionFromOldLog` -- "
}

function mavenJavaVersion() {
  skipIfJreExecution
  if [ `shouldBeCollection` == yes ] ; then
    runOnBaseDir `sclEnable` mvn --version
  else
    runOnBaseDir mvn --version
  fi
}

function mavenCreateAndRun() {
  skipIfJreExecution
  local createMavenSettings="id -u && id -g && ls -l  && mkdir -p ~/.m2 && ls -l && touch ~/.m2/settings.xml && printf '%s\n' '<!--' '  Settings file using Google Maven Central mirror to avoid too many errors from maven.' '-->' '' '<settings>' '  <mirrors>' '    <mirror>' '      <id>google-maven-central</id>' '      <name>Google Maven Central mirror</name>' '      <url>https://maven-central.storage-download.googleapis.com/maven2</url>' '      <mirrorOf>central</mirrorOf>' '    </mirror>' '  </mirrors>' '</settings>' > ~/.m2/settings.xml"
  if [ `shouldBeCollection` == yes ] ; then
    # collections dont like multiline
    runOnBaseDirBash "$createMavenSettings && `sclEnable` mvn -B archetype:generate -DgroupId=org.test.rhimg  -DartifactId=rhimg -DarchetypeArtifactId=maven-archetype-quickstart -DarchetypeVersion=1.4 -DinteractiveMode=false && cd rhimg && `sclEnable` mvn -B clean install && `sclEnable` java -cp  target/rhimg-1.0-SNAPSHOT.jar org.test.rhimg.App"
  else
    runOnBaseDirBash "$createMavenSettings && mvn -B archetype:generate -DgroupId=org.test.rhimg  -DartifactId=rhimg -DarchetypeArtifactId=maven-archetype-quickstart -DarchetypeVersion=1.4 -DinteractiveMode=false &&  cd rhimg && sed -i 's;<maven.compiler.source>1.7</maven.compiler.source>;<maven.compiler.source>1.8</maven.compiler.source>;g' pom.xml && sed -i 's;<maven.compiler.target>1.7</maven.compiler.target>;<maven.compiler.target>1.8</maven.compiler.target>;g' pom.xml && mvn -B clean install && java -cp  target/rhimg-1.0-SNAPSHOT.jar org.test.rhimg.App"
  fi
}

function javacAndJavaAndTmp() {
  skipIfJreExecution
  code=`cat $LIBCQA_SCRIPT_DIR/HelloWorld.java`
  runOnBaseDirBash "echo \"$code\" > /tmp/HelloWorld.java && javac -d /tmp  /tmp/HelloWorld.java  && java -cp /tmp  HelloWorld"
}

function javacAndJavaAndTmpOtherUser() {
  skipIfJreExecution
  code=`cat $LIBCQA_SCRIPT_DIR/HelloWorld.java`
  runOnBaseDirBashOtherUser "echo \"$code\" > /tmp/HelloWorld.java && javac -d /tmp  /tmp/HelloWorld.java  && java -cp /tmp  HelloWorld"
}

function onlyOneCollection() {
  if [ `shouldBeCollection` == yes ] ; then
    cat $(getMavenVersionOldLog) | cleanBashOutputs
    a=$(cat $(getMavenVersionOldLog) | cleanBashOutputs| wc -l)
    test $a -eq 1
  fi
}

function readlinkJava() {
  runOnBaseDir  readlink -f /usr/bin/java
}

function readlinkJavac() {
  runOnBaseDir  readlink -f /usr/bin/javac
}

function getOldLsLog() {
  getOldLog 011_lsUsrLibJvm.sh
}

function getOldLsLLog() {
  getOldLog 012_lsLUsrLibJvm.sh
}

function getOldWhoAmILog() {
  getOldLog 015_whoAmI.sh
}

function getOldJavaVersionLog() {
  getOldLog 018_javaVersion.sh
}

# The openjdk rpms dropped the parallel installability of a single major version
# (fedora dist-git commit 460bd215 "Removed parallel installs support"). Since then
# the jdk lives in the plain /usr/lib/jvm/java-NN-openjdk directory instead of the
# NVRA suffixed /usr/lib/jvm/java-NN-openjdk-NN.a.b.c-r.elX.arch one, and the
# jre-NN-openjdk-<NVRA> -> java-NN-openjdk-<NVRA> compat symlink is gone with it.
# It landed in rhel10 for every jdk, and in rhel9 (and older) from jdk25 on.
function hasNoParallelInstallability() {
  [ "0$OTOOL_JDK_VERSION" -ge "25" -o "0$OTOOL_BUILD_OS_VERSION" -ge "10" ]
}

function onlyOneJdk() {
  cat $(getOldLsLog) | cleanBashOutputs | grep java
  cat $(getOldLsLog) | cleanBashOutputs | grep jre
  javas=$(cat $(getOldLsLog) | cleanBashOutputs | grep java |wc -l)
  jres=$(cat $(getOldLsLog) | cleanBashOutputs | grep jre  |wc -l)
  #branch for jre vs jdk
  echo "otool jresdk settings is: $OTOOL_jresdk"
  if hasNoParallelInstallability ; then
    if [ "$OTOOL_jresdk" == "jre"  ] ; then
      test $javas -ge 1 -a $javas -le 1
      test $jres  -ge 4 -a $jres  -le 4
    else # JDK
      test $javas -ge 4 -a $javas -le 4
      test $jres  -ge 4 -a $jres  -le 4
    fi

  else
    if [ "$OTOOL_jresdk" == "jre"  ] ; then
      # it is interval due to rhel 7/8 diffs
      test $javas -ge 1 -a $javas -le 1
      test $jres  -ge 5 -a $jres  -le 6
    else # JDK
      # it is interval due to rhel 7/8 diffs
      test $javas -ge 5 -a $javas -le 6
      test $jres  -ge 5 -a $jres  -le 6
    fi
  fi
}

function allExeptOneAreLinks() {
  # having no match is a valid outcome here, see the jre branch below, so the
  # listings must not abort the test via set -e/pipefail before the counts are known
  cat $(getOldLsLLog) | cleanBashOutputs| grep java | grep -e "->" || echo "no java link is ok on some setups"
  cat $(getOldLsLLog) | cleanBashOutputs| grep  jre | grep -e "->" || echo "no jre link is ok on some setups"
  javasLinks=$(cat $(getOldLsLLog) | cleanBashOutputs| grep java | grep -e "->" | wc -l || true)
  jresLinks=$(cat $(getOldLsLLog) | cleanBashOutputs| grep  jre | grep -e "->" | wc -l || true)
  echo "otool jresdk settings is: $OTOOL_jresdk"
  if hasNoParallelInstallability ; then
    if [ "$OTOOL_jresdk" == "jre"  ] ; then
      # the single java* entry is the java-NN-openjdk directory itself, and it is not a link.
      # The link which used to be counted here was jre-NN-openjdk-<NVRA> -> java-NN-openjdk-<NVRA>,
      # matched only through "java" in its target, and it no longer exists
      test $javasLinks -ge 0 -a $javasLinks -le 0
      test $jresLinks  -ge 4 -a $jresLinks  -le 4
    else # JDK
      test $javasLinks -ge 3 -a $javasLinks -le 3
      test $jresLinks  -ge 4 -a $jresLinks  -le 4
    fi
  else
    if [ "$OTOOL_jresdk" == "jre"  ] ; then
      # it is interval due to rhel 7/8 diffs
      test $javasLinks -ge 1 -a $javasLinks -le 1
      test $jresLinks  -ge 5 -a $jresLinks  -le 6
    else # JDK
      # it is interval due to rhel 7/8 diffs
      test $javasLinks -ge 4 -a $javasLinks -le 5
      test $jresLinks  -ge 5 -a $jresLinks  -le 6
    fi  
  fi
  cat $(getOldLsLLog) | cleanBashOutputs| grep java | grep -v -e "->"
  cat $(getOldLsLLog) | cleanBashOutputs| grep  jre | grep -v -e "->" || echo "no jre dir is ok" #  jres are ok to not exists
  javasNonLinks=$(cat $(getOldLsLLog) | cleanBashOutputs| grep java | grep -v -e "->" | wc -l)
  jresNonLinks=$(cat $(getOldLsLLog) | cleanBashOutputs| grep  jre | grep -v -e "->" | wc -l || true)
  nonLinks=$(($javasNonLinks + $jresNonLinks))
  # it is 1, bug in jdk11, empty dir of jdk8 
  test $nonLinks -eq 1 -o $nonLinks -eq 2

}

function testUsername() {
  setUser
  cat $(getOldWhoAmILog) | grep -v -e "^+"  -e "^-" -e "Emulate Docker.*" | superTrim
  a=$(cat $(getOldWhoAmILog) | grep -v -e "^+"  -e "^-" -e "Emulate Docker.*" | superTrim)
  test $a == $USERNAME
}

function getOldMvnVersionLog() {
  getOldLog 031_mavenJavaVersion.sh
}

function getOldReadLinkJavaLog() {
  getOldLog 020_readLinkJava.sh
}

function getOldReadLinkJavacLog() {
  getOldLog 021_readLinkJavac.sh
}

function getOldJavaSlavesJavaLog() {
  getOldLog 013_alternativesJava.sh
}

function getOldJavacSlavesJavacLog() {
  getOldLog 014_alternativesJavac.sh
}

function getOldPullLog() {
  getOldLog 001_prepareDocker.sh
}

# this also ensures, same jdk is used over jre/sdk
function mavenUsesCorrectJdk() {
  skipIfJreExecution
  mavenJava=`cat $(getOldMvnVersionLog) | tail -n 3 | head -n 1 | sed "s;.*: /;/;;" | sed "s;/jre;;" | superTrim `
  cat $(getOldReadLinkJavaLog)  | grep $mavenJava
  cat $(getOldReadLinkJavacLog) | grep $mavenJava
  cat $(getOldJavaSlavesJavaLog)   | grep $mavenJava
  cat $(getOldJavacSlavesJavacLog) | grep $mavenJava
  js=`cat $(getOldJavaSlavesJavaLog)   | grep $mavenJava | wc -l`
  cs=`cat $(getOldJavacSlavesJavacLog) | grep $mavenJava | wc -l`
  # jdk11 10, jdk8 14
  test $js -gt 5 -a $js  -lt 20 
  # jdk11 28, jdk8 34
  test $cs -gt 20 -a $cs -lt 45  
}

function getOsMajor() {
  cat $(getOsOldLog) | tail -n 1   | sed "s/\..*//g" | sed "s/[^0-9]\+//g"
}

function prepareS2I() {
  #todo each shell runs in individual instance, so this caching does not work!
  if [ ! "x$s2iBin" == "x" ] ; then
    echo "$s2iBin already created, continuing"
    return
  fi
  if [ `uname -m` == "x86_64" ] ; then
    local go="https://go.dev/dl/go1.22.3.linux-amd64.tar.gz"
  elif [ `uname -m` == "s390x" ] ; then
    local go="https://go.dev/dl/go1.22.3.linux-s390x.tar.gz"
  elif [ `uname -m` == "ppc64le" ] ; then
    local go="https://go.dev/dl/go1.22.3.linux-ppc64le.tar.gz"
  elif [ `uname -m` == "aarch64" ] ; then
    local go="https://go.dev/dl/go1.22.3.linux-arm64.tar.gz"
  else
    echo $SKIPPED
    s2iBin="undef"
    return
  fi
  echo "building s2iBin"
  local d=`mktemp -d`
  pushd $d
    wget $go
    tar -xf `basename $go`
    goPath="$PWD/go/bin"
    git clone "https://github.com/openshift/source-to-image.git"
    pushd source-to-image
      git checkout tags/v1.4.0
      PATH="$PATH:$goPath" make
      s2iBin=$(find $PWD/_output/local/bin/linux/ -type f)
    popd
  popd
}

function s2iLocal() {
  prepareS2I
  setUser
  if [ "x$s2iBin" == "xundef" -o "x$s2iBin" == "x" ] ; then
    echo $SKIPPED
    return
  fi
  local d=`mktemp -d`
  pushd $d
    DF=s2iDockerFile
    # branch needed here to allow for the added variables needed for a Jenkins Build. $JENKINS_BUILD will be 
    # defined in the calling function if it is attempting to build a Jenkins plug-in.
    if [[ "$JENKINS_BUILD" == "yes" ]] ; then
        # copy the jenkins settings file to the local tmp directory
        $s2iBin build -e "$MAIN" -e "$ARGS" -e "$SETTING_ARGS" "$REPO" "$HASH" "$NAME" --assemble-user $USERNAME --as-dockerfile $DF.orig
        cp $LIBCQA_SCRIPT_DIR/jenkins_settings.xml  upload/src
    else
        # copy the maven mirror settings file to the local tmp directory
        $s2iBin build -e "$MAIN" -e "$ARGS" -e "MAVEN_SETTINGS_XML=/tmp/src/maven_mirror.xml" "$REPO" "$HASH" "$NAME" --assemble-user $USERNAME --as-dockerfile $DF.orig
        cp $LIBCQA_SCRIPT_DIR/maven_mirror.xml  upload/src
    fi
    if [ "x$OVERWRITE_USER" == x ] && [ "0$OTOOL_BUILD_OS_VERSION" -le "9" ] ; then
      #update the container file for proper functionality
      cat $DF.orig | sed "s;/usr/libexec;/usr/local;g" | sed "s;1001:0;$USERNAME:$USERNAME;g" | sed "s;/s2i/run;/s2i/run $ADDS;g;" > $DF.nw1
    else
      cat $DF.orig | sed "s;/s2i/run;/s2i/run $ADDS;g;" > $DF.nw1
    fi
    if [ "x$COMMIT_HASH" != x ] ; then
      #cd into the source folder and checkout the koji source based on the known commit
      pushd upload/src
         git checkout "$COMMIT_HASH"
      popd
    fi
    cat $DF.nw1 | tee $DF
    buildFileWithHash $DF
  popd
  rm -rf $d
}

function s2iBasic() {
  if [ "$OTOOL_jresdk" == "jre"  ] ; then
      echo "otool jresdk settings is: $OTOOL_jresdk"
      echo "$SKIPPED4"
      return 
  fi  
  if which mvn ; then
    echo "maven found"
  else
    sudo yum install -y maven git || echo $SKIPPED2
    if which mvn ; then
      echo "maven installed"
    else
      return
    fi
  fi
  local d=`mktemp -d`
  pushd $d
    mvn -B archetype:generate -DgroupId=org.test.rhimg  -DartifactId=rhimg -DarchetypeArtifactId=maven-archetype-quickstart -DarchetypeVersion=1.4 -DinteractiveMode=false
    # Need to modify this generated pom file for a maven.compiler.source & target to be 1.8 rather than 1.7.
    pushd rhimg
       sed -i "s;<maven.compiler.source>1.7</maven.compiler.source>;<maven.compiler.source>1.8</maven.compiler.source>;g" pom.xml
       sed -i "s;<maven.compiler.target>1.7</maven.compiler.target>;<maven.compiler.target>1.8</maven.compiler.target>;g" pom.xml
       echo "Print the pom.xml file."
       cat pom.xml
    popd
    git init --bare rhimgrepo
    git clone file://$d/rhimgrepo rhimgclone
    cp -vr rhimg/* rhimgclone
    pushd rhimgclone
      git config user.name "conatinerQa bot"
      git config user.email "ContBont@qa.com"
      git add *
      git commit -m "initial commit"
      git push origin master
    popd
  popd
  MAIN="JAVA_MAIN_CLASS=org.test.rhimg.App"
  ARGS="Nothing=nowhere"
  REPO="file://$d/rhimgclone" 
  NAME="hello_world"
  ADDS=""
  s2iLocal
}

# get the correct path to the s2i binary
function getImageScriptsUrl() {
  if [ "0$OTOOL_BUILD_OS_VERSION" -ge "10" ] ; then
    echo "image:///usr/libexec/s2i"
  else
    echo "image:///usr/local/s2i"
  fi
}

function s2iBinaryCopy() {
  prepareS2I
  setUser

  #$JDK_CONTAINER_IMAGE


  if [ "x$s2iBin" == "xundef" -o "x$s2iBin" == "x" ] ; then
    echo $SKIPPED
    return
  fi
  local d=`mktemp -d`
  pushd $d
    DF=s2iDockerFile
    $s2iBin build "$APP_SRC" "$BASEIMG" "$OUTIMG" --pull-policy never --context-dir=$CONTEXTDIR -r=${rev} \
                  --loglevel 1 --as-dockerfile $DF --image-scripts-url $(getImageScriptsUrl)
  buildFileWithHash $DF
  popd
  rm -rf $d
}

function s2iHsPerfDataBuild() {
  prepareS2I
  setUser
  if [ "x$s2iBin" == "xundef" -o "x$s2iBin" == "x" ] ; then
    echo $SKIPPED
    return
  fi
  local d=`mktemp -d`
  pushd $d
    DF=s2iDockerFile
    $s2iBin build --pull-policy never --as-dockerfile $DF --context-dir=$CONTEXTDIR -r=${rev} \
                   -e "MAVEN_SETTINGS_XML=/tmp/src/maven_mirror.xml" \
                   --assemble-user 185 --loglevel 1 --image-scripts-url $(getImageScriptsUrl) "$APP_SRC" "$BASEIMG" "$OUTIMG"
    # copy the maven mirror settings file next to the sources, so the assemble step does not
    # hit maven central directly and get rate limited (HTTP 429). See s2iLocal for the same trick.
    cp $LIBCQA_SCRIPT_DIR/maven_mirror.xml upload/src
    $PD_PROVIDER build -t $OUTIMG -f $DF
  popd
  rm -rf $d
  set +e
  $PD_PROVIDER run -i $DISABLE_LABEL $OUTIMG stat /tmp/hsperfdata_$USERNAME #| grep -e "stat: cannot statx '/tmp/hsperfdata_$USERNAME': No such file or directory"
  set -e
}

function getOldHsPerfDataStatLog() {
  getOldLog 216_s2iHsperfdataDirRemovalBuild.sh
}

function s2iHsPerfDataCheck() {
  skipIfJreExecution
  skipIfRhel7Execution
  setUser
  cat $(getOldHsPerfDataStatLog) | cleanBashOutputs | grep -e "stat: cannot statx '/tmp/hsperfdata_$USERNAME': No such file or directory"
}

function s2iLocalDeps() {
  skipIfJreExecution
  MAIN="JAVA_MAIN_CLASS=org.judovana.calendarmaker.App"
  ARGS="MAVEN_ARGS=install -pl org.judovana.calendarmaker:CalendarMaker -am"
  REPO="https://github.com/judovana/CalendarMaker.git" 
  NAME="local_deps"
  ADDS="-- --save-wall=aaa.pdf -nowizard -noload -height=1000"
  s2iLocal
}

function s2iLocalDepsNoInstall() {
  skipIfJreExecution
  MAIN="JAVA_MAIN_CLASS=org.judovana.calendarmaker.App"
  ARGS="nothing=nowhere"
  REPO="https://github.com/judovana/CalendarMaker.git" 
  NAME="local_deps_noinst"
  ADDS="-- --save-wall=aaa.pdf -nowizard -noload -height=1000"
  s2iLocal
}


function s2iLocaMultiModWorksNoMain() {
  skipIfJreExecution
  MAIN="Nothing=nowhere"
  ARGS="MAVEN_ARGS=install -Dheadless -pl fake-koji:koji-scm -am"
  SETTING_ARGS="MAVEN_SETTINGS_XML=/tmp/src/jenkins_settings.xml"
  REPO="https://github.com/judovana/jenkins-scm-koji-plugin.git" 
  NAME="multimod_nomain"
  ADDS=""
  COMMIT_HASH="048d32f1a311ae97c87bd885dd17cac6dddb5f94"
  JENKINS_BUILD="yes"
  s2iLocal
}

function s2iLocaMultiModWorksMain() {
  skipIfJreExecution
  MAIN="JAVA_MAIN_CLASS=org.fakekoji.core.DummyMain"
  ARGS="MAVEN_ARGS=install -Dheadless -pl fake-koji:koji-scm -am"
  SETTING_ARGS="MAVEN_SETTINGS_XML=/tmp/src/jenkins_settings.xml"
  REPO="https://github.com/judovana/jenkins-scm-koji-plugin.git" 
  NAME="multimod_main"
  ADDS=""
  COMMIT_HASH="048d32f1a311ae97c87bd885dd17cac6dddb5f94"
  JENKINS_BUILD="yes"
  s2iLocal 
}

function s2iBinaryOnlyMode() {
  skipIfJreExecution
  APP_SRC="https://github.com/jboss-container-images/openjdk-test-applications"
  CONTEXTDIR="spring-boot-sample-simple/target" # trigger binary build
  rev="master"
  OUTIMG="s2i-out"
  BASEIMG="$HASH"
  s2iBinaryCopy
}

function s2ihsperfdataDirRemovalBuild() {
  # We only want to run this check on ubi 9 or higher images.
  skipIfJreExecution
  skipIfRhel7Execution
  APP_SRC="https://github.com/jboss-container-images/openjdk-test-applications"
  CONTEXTDIR="spring-boot-sample-simple"
  rev="master"
  OUTIMG="s2i-out"
  BASEIMG="$HASH"
  s2iHsPerfDataBuild
}

function getS2iLocalDepsBuildLog() {
  getOldLog 211_s2iLocaDepsWorks.sh
}

function getS2iLocalDepsNoInstallBuildLog() {
  getOldLog 214_s2iLocaDepsNoInstallWorks.sh
}


function getS2iLocaMultiModWorksNoMainLog() {
  getOldLog 212_s2iLocaMultiModWorksNoMain.sh
}

function getS2iLocaMultiModWorksMainLog() {
  getOldLog 213_s2iLocaMultiModWorksMain.sh
}

function getS2iLocaBasicLog() {
  getOldLog 410_s2iLocaBasic.sh
}

function runHashByPodman() {
  prepareS2I
  if [ "x$s2iBin" == "xundef" -o "x$s2iBin" == "x" ] ; then
    echo $SKIPPED
    return
  else
    $PD_PROVIDER run $DISABLE_LABEL $1
  fi
}

function runS2iLocaBasic() {
  skipIfJreExecution
  local nwhash=`cat $(getS2iLocaBasicLog)  | tail -n 4 | head -n 1`
  runHashByPodman $nwhash
}

function runS2iLocaDeps() {
  skipIfJreExecution
  local nwhash=`cat $(getS2iLocalDepsBuildLog)  | tail -n 4 | head -n 1`
  runHashByPodman $nwhash
}

function checkHardcodedMaven() {
  skipIfJreExecution
  cat $(getOldMvnVersionLog)
  cat $(getOldMvnVersionLog) | grep "Apache Maven"
  if [ `getOsMajor` -eq 9 ] ; then
    cat $(getOldMvnVersionLog) | grep "Apache Maven 3.9"
  elif [ `getOsMajor` -eq 8 ] ; then
    cat $(getOldMvnVersionLog) | grep "Apache Maven 3.8"
  elif [ `getOsMajor` -eq 7 ] ; then
    cat $(getOldMvnVersionLog) | grep "Apache Maven 3.6"
  else
    cat $(getOldMvnVersionLog) | grep "Apache Maven 3."
  fi
}

function checkHardcodedJdks() {
  JRE_8_VERSION='1.8.0_514-b01'
  JRE_11_VERSION='11.0.33.1+1-LTS'
  JRE_17_VERSION='17.0.21.1+2-LTS'
  JRE_21_VERSION='21.0.13.1+2-LTS'
  JRE_25_VERSION='25.0.5.1+2'
  if [ "$OTOOL_jresdk" == "jre"  ] ; then
    echo "otool jresdk settings is: $OTOOL_jresdk"
    echo "Check version based off java -version call."
    cat $(getOldJavaVersionLog)
    cat $(getOldJavaVersionLog) | grep "openjdk version"
    cat $(getOldJavaVersionLog) | grep -e "$JRE_11_VERSION" -e "$JRE_8_VERSION" -e "$JRE_17_VERSION" -e "$JRE_21_VERSION" -e "$JRE_25_VERSION"

  else
    cat $(getOldMvnVersionLog)
    cat $(getOldMvnVersionLog) | grep "Java version:"
    cat $(getOldMvnVersionLog) | \
      grep -e "Java version: ${JRE_8_VERSION%%-*}"  \
           -e "Java version: ${JRE_11_VERSION%%+*}" \
           -e "Java version: ${JRE_17_VERSION%%+*}" \
           -e "Java version: ${JRE_21_VERSION%%+*}" \
           -e "Java version: ${JRE_25_VERSION%%+*}"
  fi    

}

function checkJdkMajorVersion() {
  # Otool provides the major version via ENV VAR 'OTOOL_JDK_VERSION'
  echo "Expected Major Version for Java is: $OTOOL_JDK_VERSION"
  if [[ $OTOOL_JDK_VERSION -eq 11 ]]; then
    VERSION_CHECK_KEY='openjdk version \"11.0'
  elif [[ $OTOOL_JDK_VERSION -eq 8 ]]; then
    VERSION_CHECK_KEY='openjdk version \"1.8'
  elif [[ $OTOOL_JDK_VERSION -eq 17 ]]; then
    VERSION_CHECK_KEY='openjdk version \"17.0'
  elif [[ $OTOOL_JDK_VERSION -eq 21 ]]; then
    VERSION_CHECK_KEY='openjdk version \"21.0'
  elif [[ $OTOOL_JDK_VERSION -eq 25 ]]; then
    VERSION_CHECK_KEY='openjdk version \"25.0' 
  else
    echo "Environment variable 'OTOOL_JDK_VERSION' not accepted. Please Debug."
    VERSION_CHECK_KEY='-1'
    return -1
  fi

  cat $(getOldJavaVersionLog) | grep -e "$VERSION_CHECK_KEY"
}

#### Security-related checks ####

function lsalPasswd() {
  runOnBaseDir  ls -al /etc/passwd
}

function statPasswd() {
  runOnBaseDir  stat -c %u,%g,%a /etc/passwd
}

function getlsaletcpasswdOldLog() {
  getOldLog 006_reproducerOPENJDK-312_lsalpasswd.sh
}

function getStatetcpasswdOldLog() {
  getOldLog 006_reproducerOPENJDK-312_statpasswd.sh
}

function testGrpPasswd() {
  echo "Check group permissions on /etc/passwd file."

  a=$(cat $(getlsaletcpasswdOldLog)| tail -1 | cut -d ' ' -f 1)
  b=$(cat $(getStatetcpasswdOldLog)| tail -1 | superTrim)

  test $b = "0,0,644"
  test $a = "-rw-r--r--."
}

# Functions to record the container Image Size. Later the size will be evaluated to ensure
# limited increase in file size.

function convertToBytes() {
  # Convert given size into bytes.
  # Supported, Byte kBytes, MBytes and GBytes.
  # $1 is the raw size $2 is the units.

  FILE_SIZE_BYTES=0
  if [ -z "$1" ]
  then
    echo "No value passed in. Error converting to Bytes."
    return 12
  fi
  case "$2" in

    "B" | "b" )
    # Unit in Bytes
    let "FILE_SIZE_BYTES=$1"
    ;;

    "kB" | "kb" )
    # Unit in KiloBytes
    let "FILE_SIZE_BYTES=$1*1024"
    ;;

    "MB" | "mb" )
    # Unit in MegaBytes
    let "FILE_SIZE_BYTES=$1*1024*1024"
    ;;

    "GB" | "gb" )
    # Unit in GigaBytes
    let "FILE_SIZE_BYTES=$1*1024*1024*1024"
    ;;
  esac
  echo "Size in Bytes: $FILE_SIZE_BYTES"
}

function imgSzGet() {
  echo "Container Image Size:"
  $PD_PROVIDER images --no-trunc --format "{{.ID}} {{.Size}}" | grep "$HASH"

}

function getImageSizeLog() {
  getOldLog 004_imageSizeGet.sh
}

function getImageSizeRawFromLog() {
  RAW_IMAGE_SIZE=$(cat $(getImageSizeLog)| tail -1 | sed -n -e "s/^.*:$HASH //p" |  frontTrim | cut -d ' ' -f 1)
}

function getImageSizeUnitFromLog() {
  RAW_IMAGE_SIZE_UNIT=$(cat $(getImageSizeLog)| tail -1 | sed -n -e "s/^.*:$HASH //p" | frontTrim | cut -d ' ' -f 2)
}

function imgSzChck() {
  echo "Write Image Size to properties file."
  getImageSizeRawFromLog
  getImageSizeUnitFromLog
  convertToBytes $RAW_IMAGE_SIZE $RAW_IMAGE_SIZE_UNIT
  echo "Report file size in Bytes to ContainerQa Property File."

  echo "container.size.provider=${FILE_SIZE_BYTES}" >> $CONTAINERQA_PROPERTIES
}

function checkJavaHomeEnvVar() {
  echo "JAVA_HOME variable is: "
  runOnBaseDir bash -c 'echo $JAVA_HOME'
}

function checkJavaHomeEnvExists() {
  runOnBaseDir bash -c 'ls -l $JAVA_HOME'
  runOnBaseDir bash -c 'ls -l $JAVA_HOME/bin'
  runOnBaseDir bash -c 'ls -l $JAVA_HOME/bin/java'
}

function checkJavaHomeEnvIsFile() {
  runOnBaseDir bash -c 'test -d $JAVA_HOME'
  runOnBaseDir bash -c 'test -d $JAVA_HOME/bin'
  runOnBaseDir bash -c 'test -f $JAVA_HOME/bin/java'
}

function checkJavaHomeEnvVarValid() {
  runOnBaseDir bash -c '$JAVA_HOME/bin/java -version'
}


function otherUserRun() {
  set +e
  #There is no test here. The call's output must be checked.
  runOnBaseDirOtherUser
  set -e
}

function getotherUserRunOldLog() {
  getOldLog 101-01__reproducerOPENJDK-533_otherUserRun.sh
}

function checkOtherUserWorks() {
  echo "Validate that other users beside the default user (default or jboss) can run the container."
  local OUTPUT=$(cat $(getotherUserRunOldLog)|grep "Permission denied") 

  test -z "$OUTPUT"
}

# This test is added to check that tar is installed in all Openjdk images.
#  https://issues.redhat.com/browse/OPENJDK-2588
function testTarIsInstalled() {
  runOnBaseDir  tar --version
}
#  SECTION FOR BUILDING CONTAINER IMAGES FOR TEST. 
#   Ultimately these may be broken out to seperate file.

function newUserCheck() {
  skipIfRhel7Execution
  local podmanfile=Containerfile
  local IMAGE_UNDER_TEST=$HASH

    cat <<EOF > $podmanfile
  FROM $IMAGE_UNDER_TEST
  USER root
  RUN whoami
  RUN adduser test
  RUN id test
EOF
    $PD_PROVIDER build -f $podmanfile .

}

function setupAlgorithmTesting {
  # Skipping the FIPS tests if $OTOOL_CONTAINERQA_RUNCRYPTO is set to anything other than "true"
  if [ "$OTOOL_CONTAINERQA_RUNCRYPTO" != "true"  ] ; then
    echo "$SKIPPED8"
    exit 0
  fi

  checkAlgorithmsCode=`cat $LIBCQA_SCRIPT_DIR/algorithmTesting/CheckAlgorithms.java | sed -e "s/'//g"` # the ' characters are escaping and making problems, deleting them here
  cipherListCode=`cat $LIBCQA_SCRIPT_DIR/algorithmTesting/CipherList.java`

  local configFileName=$(bash $LIBCQA_SCRIPT_DIR/algorithmTesting/chooseAlgorithmConfigFile.sh $OTOOL_cryptosetup $OTOOL_BUILD_OS_VERSION)
  algorithmsConfigFileContent=`cat $LIBCQA_SCRIPT_DIR/algorithmTesting/$configFileName `
}

function checkHostAndContainerCryptoPolicy() {
  hostCryptoPolicy=`update-crypto-policies --show`
  containerCryptoPolicy=`runOnBaseDirBash "update-crypto-policies --show"`

  # host is RHEL in FIPS mode, the crypto policies on host and in the container should match
  if [ "$OTOOL_OS_NAME" == "el" ] && [ "$OTOOL_cryptosetup" == "fips" ] ; then
    if [ "$hostCryptoPolicy" == "$containerCryptoPolicy" ] ; then
      echo "Crypto policy on RHEL host is the same as in the container ($containerCryptoPolicy), which was expected."
      exit 0
    else
      echo "Crypto policy on RHEL host ($hostCryptoPolicy) is not the same as in the container ($containerCryptoPolicy), which was unexpected."
      exit 1
    fi

  # host is not RHEL in FIPS mode, the crypto policies may or may not match, just logging them
  else
    echo "Crypto policy on host is $hostCryptoPolicy, and in container $containerCryptoPolicy."
    exit 0
  fi
}

function validateManualSettingFipsWithNoCrash() {
  set +e
  runOnBaseDirBashRootUser "update-crypto-policies --set FIPS"
  containerReturnCode="$?"
  set -e

  # host is RHEL in FIPS mode, the command should fail (return non-zero exit code) in container
  if [ "$OTOOL_OS_NAME" == "el" ] && [ "$OTOOL_cryptosetup" == "fips" ] ; then
    if [ "$containerReturnCode" != 0 ] ; then
      echo "RHEL host is in FIPS, container returned $containerReturnCode, which was expected."
      exit 0
    else
      echo "RHEL host is in FIPS, container returned $containerReturnCode, which was unexpected, expected not zero."
      exit 1
    fi

  # host is RHEL not in FIPS mode, the command shouldn't fail
  elif [ "$OTOOL_OS_NAME" == "el" ] ; then
    if [ "$containerReturnCode" == 0 ] ; then
      echo "RHEL host is not in FIPS, container returned $containerReturnCode, which was expected."
      exit 0
    else
      echo "RHEL host is not in FIPS, container returned $containerReturnCode, which was unexpected, expected zero."
      exit 1
    fi

  # other variants (for example Fedora), the behavior is just logged
  else
    echo "Non-RHEL host, undefined FIPS, container returned $containerReturnCode."
    exit 0
  fi
}

function listCryptoAlgorithms() {
  skipIfJreExecution
  set +x

  commandAlgorithms="echo '$checkAlgorithmsCode' > /tmp/CheckAlgorithms.java && echo '$cipherListCode' > /tmp/CipherList.java && echo '$algorithmsConfigFile' > /tmp/config.txt && javac -d /tmp /tmp/CheckAlgorithms.java /tmp/CipherList.java && java -cp /tmp CheckAlgorithms list algorithms"

  echo "runOnBaseDirBash $commandAlgorithms"
  runOnBaseDirBash "$commandAlgorithms" 2>&1| tee $REPORT_FILE
  set -x
}

function listCryptoProviders() {
  skipIfJreExecution
  set +x

  commandProviders="echo '$checkAlgorithmsCode' > /tmp/CheckAlgorithms.java && echo '$cipherListCode' > /tmp/CipherList.java && echo '$algorithmsConfigFile' > /tmp/config.txt && javac -d /tmp /tmp/CheckAlgorithms.java /tmp/CipherList.java && java -cp /tmp CheckAlgorithms list providers"

  echo "runOnBaseDirBash $commandProviders"
  runOnBaseDirBash "$commandProviders" 2>&1| tee $REPORT_FILE
  set -x
}

function assertCryptoAlgorithms() {
  skipIfJreExecution
  set +x

  commandAlgorithms="echo '$checkAlgorithmsCode' > /tmp/CheckAlgorithms.java && echo '$cipherListCode' > /tmp/CipherList.java && echo '$algorithmsConfigFileContent' > /tmp/config.txt && javac -d /tmp /tmp/CheckAlgorithms.java /tmp/CipherList.java && java -cp /tmp CheckAlgorithms assert algorithms /tmp/config.txt"

  echo "runOnBaseDirBash $commandAlgorithms"
  runOnBaseDirBash "$commandAlgorithms" 2>&1| tee $REPORT_FILE
  set -x
}

function assertCryptoProviders() {
  skipIfJreExecution
  set +x

  commandProviders="echo '$checkAlgorithmsCode' > /tmp/CheckAlgorithms.java && echo '$cipherListCode' > /tmp/CipherList.java && echo '$algorithmsConfigFileContent' > /tmp/config.txt && javac -d /tmp /tmp/CheckAlgorithms.java /tmp/CipherList.java && java -cp /tmp CheckAlgorithms assert providers /tmp/config.txt"

  echo "runOnBaseDirBash $commandProviders"
  runOnBaseDirBash "$commandProviders" 2>&1| tee $REPORT_FILE
  set -x
}


function tryJreCompilation() {
  local mountFailures=0
  runOnBaseDirBashWithMount "ls -l /" "$1" || let mountFailures="$mountFailures+1"
  runOnBaseDirBashWithMount "ls -ld /testsDir" "$1" || let mountFailures="$mountFailures+10"
  runOnBaseDirBashWithMount "ls -l /testsDir | grep \\.java$" "$1" || let mountFailures="$mountFailures+100"
  if [ "0$mountFailures" -gt 0 ] ; then
    echo "$SKIPPED10"
    exit 0
  fi
  local v=$(runOnBaseDirBashWithMount "java -version " 2>&1 | grep  "openjdk version" | head -n 1)
  if  echo "$v" | grep '"1.8'  ||  echo "$v" | grep '"11' ; then
    echo "$SKIPPED11"
    exit 0
  else
    echo '17+, going on'
  fi
  runOnBaseDirBashWithMount "java /testsDir/InProcessCompileDemo.java $OTOOL_JDK_VERSION" "$1"
}

