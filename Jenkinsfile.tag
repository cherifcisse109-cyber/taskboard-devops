// Pipeline 3 : build versionne sur tag vX.Y.Z avec archivage d'artefacts
// Job Jenkins : Multibranch Pipeline avec "Discover tags"
// Script Path : Jenkinsfile.tag

def NODE_VERSIONS = ['18', '20', '22']
def SAFE_BUILD_ID = { ->
  def value = (env.BUILD_TAG ?: "build-${env.BUILD_NUMBER ?: 'unknown'}").replaceAll('[^A-Za-z0-9_.-]', '-')
  value.length() > 50 ? value.substring(value.length() - 50) : value
}
def IMAGE_NAME = { version, nodeVersion ->
  "taskboard:${version}-node${nodeVersion}-${SAFE_BUILD_ID()}"
}
def CONTAINER_NAME = { nodeVersion ->
  "taskboard-${SAFE_BUILD_ID()}-node${nodeVersion}"
}

pipeline {
  agent {
    label "${params.DOCKER_AGENT_LABEL}"
  }
  options {
    timestamps()
    timeout(time: 45, unit: 'MINUTES')
    buildDiscarder(logRotator(numToKeepStr: '30', artifactNumToKeepStr: '30'))
    skipDefaultCheckout(true)
  }
  parameters {
    string(name: 'DOCKER_AGENT_LABEL', defaultValue: 'docker',
           description: 'Label Jenkins du worker Linux equipe de Docker.')
    booleanParam(name: 'FORCE_SMOKE_FAIL', defaultValue: false,
                 description: 'Demonstration : force un echec du smoke test.')
  }

  stages {
    stage('Build versionne (tag)') {
      when {
        tag pattern: 'v\\d+\\.\\d+\\.\\d+', comparator: 'REGEXP'
      }
      stages {
        stage('Checkout') {
          steps {
            sh 'rm -rf artifacts && mkdir -p artifacts/logs artifacts/images artifacts/ports'
            checkout scm
          }
        }

        stage('Validation de version') {
          steps {
            sh '''#!/usr/bin/env bash
              set -Eeuo pipefail
              if [[ ! "$TAG_NAME" =~ ^v[0-9]+\\.[0-9]+\\.[0-9]+$ ]]; then
                echo "ERREUR : tag invalide ($TAG_NAME); format attendu : vX.Y.Z" >&2
                exit 1
              fi
              tag_version="${TAG_NAME#v}"
              package_version="$(node -p "require('./app/package.json').version")"
              printf 'Tag = %s | package.json = %s\\n' "$TAG_NAME" "$package_version"
              if [[ "$package_version" != "$tag_version" ]]; then
                echo "ERREUR : package.json ($package_version) ne correspond pas au tag ($tag_version)" >&2
                exit 1
              fi
              printf '%s\\n' "$tag_version" > artifacts/version.txt
            '''
          }
        }

        stage('Setup') {
          steps {
            sh '''#!/usr/bin/env bash
              set -Eeuo pipefail
              for tool in node docker curl gzip sha256sum date; do
                command -v "$tool" >/dev/null || {
                  echo "ERREUR : outil requis absent : $tool" >&2
                  exit 1
                }
              done
              node --version
              if [[ ! "$(date +%s%N)" =~ ^[0-9]+$ ]]; then
                echo 'ERREUR : GNU date avec precision nanoseconde est requis.' >&2
                exit 1
              fi
              docker version
              sed -i 's/\\r$//' scripts/smoke.sh
              chmod +x scripts/smoke.sh
            '''
          }
        }

        stage('Build') {
          steps {
            script {
              def version = env.TAG_NAME.substring(1)
              parallel NODE_VERSIONS.collectEntries { nodeVersion ->
                def image = IMAGE_NAME(version, nodeVersion)
                ["Build Node ${nodeVersion}": {
                  withEnv(["NODE_VERSION=${nodeVersion}", "IMAGE_REF=${image}"]) {
                    sh '''#!/usr/bin/env bash
                      set -Eeuo pipefail
                      docker build --progress=plain \\
                        --label "ci.taskboard.build=$BUILD_TAG" \\
                        --build-arg NODE_VERSION="$NODE_VERSION" \\
                        --build-arg APP_VERSION="${TAG_NAME#v}" \\
                        -t "$IMAGE_REF" app 2>&1 | tee "artifacts/logs/build-node${NODE_VERSION}.log"
                    '''
                  }
                }]
              }
            }
          }
        }

        stage('Tailles des images') {
          steps {
            script {
              def version = env.TAG_NAME.substring(1)
              def rows = ['node_version,image,image_size_bytes']
              NODE_VERSIONS.each { nodeVersion ->
                def image = IMAGE_NAME(version, nodeVersion)
                def size = sh(
                  script: "docker image inspect --format='{{.Size}}' '${image}'",
                  returnStdout: true
                ).trim()
                if (!(size ==~ /[0-9]+/)) {
                  error("Taille Docker invalide pour ${image}: ${size}")
                }
                rows << "${nodeVersion},${image},${size}"
              }
              writeFile file: 'artifacts/image-sizes.csv', text: rows.join('\n') + '\n'
            }
          }
        }

        stage('Mesure du cache Docker') {
          steps {
            script {
              def version = env.TAG_NAME.substring(1)
              def image = IMAGE_NAME(version, '22')
              withEnv(["IMAGE_REF=${image}"]) {
                sh '''#!/usr/bin/env bash
                  set -Eeuo pipefail
                  cold_start_ns=$(date +%s%N)
                  docker build --no-cache --progress=plain \\
                    --label "ci.taskboard.build=$BUILD_TAG" \\
                    --build-arg NODE_VERSION=22 \\
                    --build-arg APP_VERSION="${TAG_NAME#v}" \\
                    -t "$IMAGE_REF" app 2>&1 | tee artifacts/logs/build-cache-cold-node22.log
                  cold_end_ns=$(date +%s%N)
                  cold_ms=$(( (cold_end_ns - cold_start_ns) / 1000000 ))

                  warm_start_ns=$(date +%s%N)
                  docker build --progress=plain \\
                    --label "ci.taskboard.build=$BUILD_TAG" \\
                    --build-arg NODE_VERSION=22 \\
                    --build-arg APP_VERSION="${TAG_NAME#v}" \\
                    -t "$IMAGE_REF" app 2>&1 | tee artifacts/logs/build-cache-warm-node22.log
                  warm_end_ns=$(date +%s%N)
                  warm_ms=$(( (warm_end_ns - warm_start_ns) / 1000000 ))

                  if grep -q 'CACHED' artifacts/logs/build-cache-warm-node22.log; then
                    cache_hits=yes
                  else
                    cache_hits=no
                  fi
                  if (( warm_ms < cold_ms )); then
                    warm_faster=yes
                  else
                    warm_faster=no
                  fi
                  printf 'cold_ms,warm_ms,warm_build_cache_hit,warm_faster\\n%s,%s,%s,%s\\n' \\
                    "$cold_ms" "$warm_ms" "$cache_hits" "$warm_faster" \\
                    > artifacts/docker-cache-times.csv
                  if [[ "$cache_hits" != yes || "$warm_faster" != yes ]]; then
                    echo 'ERREUR : le build chaud doit reutiliser une couche et etre plus rapide.' >&2
                    exit 1
                  fi
                '''
              }
            }
          }
        }

        stage('Mesure du .dockerignore') {
          steps {
            withEnv(["APP_VERSION=${env.TAG_NAME.substring(1)}",
                     "SAFE_BUILD_ID=${SAFE_BUILD_ID()}"]) {
              sh '''#!/usr/bin/env bash
                set -Eeuo pipefail
                temp_contexts=$(mktemp -d)
                trap 'rm -rf -- "$temp_contexts"' EXIT
                mkdir -p "$temp_contexts/with-ignore" "$temp_contexts/without-ignore"
                cp -a app/. "$temp_contexts/with-ignore/"
                cp -a app/. "$temp_contexts/without-ignore/"
                rm -f "$temp_contexts/without-ignore/.dockerignore"

                for context in with-ignore without-ignore; do
                  mkdir -p "$temp_contexts/$context/artifacts"
                  dd if=/dev/urandom \\
                    of="$temp_contexts/$context/artifacts/context-probe.bin" \\
                    bs=1048576 count=8 status=none
                done

                printf 'context,elapsed_seconds,transferred_context\\n' \\
                  > artifacts/docker-context-times.csv
                for context in with-ignore without-ignore; do
                  image="taskboard:context-${context}-${SAFE_BUILD_ID}"
                  log="artifacts/logs/context-${context}.log"
                  start_ns=$(date +%s%N)
                  docker build --no-cache --progress=plain \\
                    --label "ci.taskboard.build=$BUILD_TAG" \\
                    --build-arg NODE_VERSION=22 \\
                    --build-arg APP_VERSION="$APP_VERSION" \\
                    -t "$image" -f "$temp_contexts/$context/Dockerfile" \\
                    "$temp_contexts/$context" 2>&1 | tee "$log"
                  end_ns=$(date +%s%N)
                  elapsed_ms=$(( (end_ns - start_ns) / 1000000 ))
                  transferred=$(grep -E 'transferring context:' "$log" | tail -n 1 \\
                    | sed -E 's/.*transferring context: ([^ ]+).*/\\1/' || true)
                  printf '%s,%s,%s\\n' "$context" "$elapsed_ms" \\
                    "${transferred:-not-reported}" >> artifacts/docker-context-times.csv
                done
              '''
            }
          }
        }

        stage('Run (Docker)') {
          steps {
            script {
              def version = env.TAG_NAME.substring(1)
              parallel NODE_VERSIONS.collectEntries { nodeVersion ->
                def image = IMAGE_NAME(version, nodeVersion)
                def container = CONTAINER_NAME(nodeVersion)
                ["Run Node ${nodeVersion}": {
                  withEnv(["NODE_VERSION=${nodeVersion}", "IMAGE_REF=${image}",
                           "CONTAINER_NAME=${container}"]) {
                    sh '''#!/usr/bin/env bash
                      set -Eeuo pipefail
                      docker run -d --name "$CONTAINER_NAME" \\
                        --label "ci.taskboard.build=$BUILD_TAG" \\
                        --publish 127.0.0.1::3000 "$IMAGE_REF" \\
                        > "artifacts/logs/run-node${NODE_VERSION}.log"
                      port=$(docker port "$CONTAINER_NAME" 3000/tcp | awk -F: 'END {print $NF}')
                      if [[ ! "$port" =~ ^[0-9]+$ ]]; then
                        echo "ERREUR : port hote invalide pour $CONTAINER_NAME: $port" >&2
                        exit 1
                      fi
                      printf '%s\\n' "$port" > "artifacts/ports/node${NODE_VERSION}.txt"
                    '''
                  }
                }]
              }
            }
          }
        }

        stage('Readiness') {
          steps {
            script {
              parallel NODE_VERSIONS.collectEntries { nodeVersion ->
                ["Readiness Node ${nodeVersion}": {
                  withEnv(["NODE_VERSION=${nodeVersion}"]) {
                    sh '''#!/usr/bin/env bash
                      set -Eeuo pipefail
                      port=$(cat "artifacts/ports/node${NODE_VERSION}.txt")
                      url="http://127.0.0.1:$port/health"
                      for attempt in $(seq 1 30); do
                        if curl --fail --silent --max-time 2 "$url" >/dev/null; then
                          printf 'GET /health -> 200 (%s attempts)\\n' "$attempt" \\
                            > "artifacts/readiness-node${NODE_VERSION}.txt"
                          exit 0
                        fi
                        sleep 1
                      done
                      echo "ERREUR : /health ne repond pas apres 30 secondes : $url" >&2
                      curl --fail --show-error --max-time 2 "$url"
                    '''
                  }
                }]
              }
            }
          }
        }

        stage('Smoke Test') {
          steps {
            script {
              def force = params.FORCE_SMOKE_FAIL ? '1' : '0'
              parallel NODE_VERSIONS.collectEntries { nodeVersion ->
                ["Smoke Node ${nodeVersion}": {
                  withEnv(["NODE_VERSION=${nodeVersion}", "FORCE_SMOKE_FAIL=${force}"]) {
                    sh '''#!/usr/bin/env bash
                      set -Eeuo pipefail
                      port=$(cat "artifacts/ports/node${NODE_VERSION}.txt")
                      SMOKE_FORCE_FAIL="$FORCE_SMOKE_FAIL" ./scripts/smoke.sh \\
                        "http://127.0.0.1:$port" \\
                        "artifacts/smoke-node${NODE_VERSION}.txt"
                    '''
                  }
                }]
              }
            }
          }
        }
      }
    }
  }

  post {
    always {
      script {
        def tagName = env.TAG_NAME ?: ''
        def validTag = tagName ==~ /v[0-9]+\.[0-9]+\.[0-9]+/
        def version = validTag ? tagName.substring(1) : 'unknown'
        def buildId = SAFE_BUILD_ID()
        def buildResult = currentBuild.currentResult ?: 'UNKNOWN'

        catchError(buildResult: 'FAILURE', stageResult: 'FAILURE',
                   message: 'Echec de la collecte ou de la verification des artefacts.') {
          withEnv(["FINAL_VERSION=${version}", "SAFE_BUILD_ID=${buildId}",
                   "BUILD_RESULT=${buildResult}",
                   "NODE_VERSIONS=${NODE_VERSIONS.join(' ')}"]) {
            sh '''#!/usr/bin/env bash
              set -Eeuo pipefail
              mkdir -p artifacts/logs artifacts/images
              errors=0
              printf 'node_version,image,image_size_bytes\\n' > artifacts/image-sizes.csv.tmp
              if [[ -f artifacts/image-sizes.csv ]]; then
                mv artifacts/image-sizes.csv artifacts/image-sizes.csv.tmp
              fi

              if [[ -f artifacts/version.txt && "$FINAL_VERSION" != 'unknown' ]]; then
                if docker info >/dev/null 2>&1; then
                  for node_version in $NODE_VERSIONS; do
                    image="taskboard:${FINAL_VERSION}-node${node_version}-${SAFE_BUILD_ID}"
                    if docker image inspect "$image" >/dev/null 2>&1; then
                      size=$(docker image inspect --format='{{.Size}}' "$image")
                      if ! grep -q "^${node_version}," artifacts/image-sizes.csv.tmp; then
                        printf '%s,%s,%s\\n' "$node_version" "$image" "$size" \\
                          >> artifacts/image-sizes.csv.tmp
                      fi
                      archive="artifacts/images/taskboard-${FINAL_VERSION}-node${node_version}.tar.gz"
                      if docker save "$image" | gzip -c > "$archive"; then
                        if ! gzip -t "$archive"; then
                          echo "ERREUR : archive gzip invalide : $archive" \\
                            | tee -a artifacts/logs/archive.log >&2
                          errors=1
                        fi
                      else
                        echo "ERREUR : export Docker impossible : $image" \\
                          | tee -a artifacts/logs/archive.log >&2
                        errors=1
                      fi
                    else
                      echo "Image absente (build non termine) : $image" \\
                        | tee -a artifacts/logs/archive.log
                    fi
                  done

                  while IFS= read -r container; do
                    [[ -n "$container" ]] || continue
                    name=$(docker inspect -f '{{.Name}}' "$container" | tr -d '/')
                    if ! docker logs "$container" \\
                        > "artifacts/logs/container-${name}.log" 2>&1; then
                      echo "ERREUR : lecture des logs impossible pour $container" \\
                        | tee -a artifacts/logs/archive.log >&2
                      errors=1
                    fi
                  done < <(docker ps -aq --filter "label=ci.taskboard.build=$BUILD_TAG")
                else
                  echo 'ERREUR : moteur Docker injoignable pendant la collecte.' \\
                    | tee -a artifacts/logs/archive.log >&2
                  errors=1
                fi
              fi
              mv artifacts/image-sizes.csv.tmp artifacts/image-sizes.csv

              shopt -s nullglob
              archives=(artifacts/images/*.tar.gz)
              if (( ${#archives[@]} > 0 )); then
                if ! (cd artifacts/images && sha256sum *.tar.gz > SHA256SUMS.txt \\
                      && sha256sum --check SHA256SUMS.txt); then
                  echo 'ERREUR : generation ou verification SHA-256 impossible.' \\
                    | tee -a artifacts/logs/archive.log >&2
                  errors=1
                fi
              fi

              {
                echo 'Pipeline      : Build versionne (tag)'
                echo "Job / Build   : $JOB_NAME #$BUILD_NUMBER"
                echo "Tag           : ${TAG_NAME:-indisponible}"
                if [[ -f artifacts/version.txt ]]; then
                  echo "Version validee : $(cat artifacts/version.txt)"
                else
                  echo 'Validation version : echouee ou non executee'
                fi
                echo "Resultat Jenkins avant archivage : $BUILD_RESULT"
                if (( errors > 0 )); then
                  echo 'Collecte / SHA-256 : FAILED'
                elif (( ${#archives[@]} > 0 )); then
                  echo 'Collecte / SHA-256 : PASSED'
                else
                  echo 'Collecte / SHA-256 : N/A (aucune image produite)'
                fi
                echo '--- Tailles des images (octets) ---'
                cat artifacts/image-sizes.csv
                if [[ -f artifacts/docker-cache-times.csv ]]; then
                  echo '--- Mesures du cache Docker ---'
                  cat artifacts/docker-cache-times.csv
                fi
                if [[ -f artifacts/docker-context-times.csv ]]; then
                  echo '--- Mesures du .dockerignore ---'
                  cat artifacts/docker-context-times.csv
                fi
                echo '--- Resultats smoke ---'
                smoke_files=(artifacts/smoke-node*.txt)
                if (( ${#smoke_files[@]} > 0 )); then
                  for result in "${smoke_files[@]}"; do cat "$result"; done
                else
                  echo 'Aucun resultat smoke genere.'
                fi
                if [[ -f artifacts/images/SHA256SUMS.txt ]]; then
                  echo '--- SHA256SUMS.txt ---'
                  cat artifacts/images/SHA256SUMS.txt
                else
                  echo 'Aucune archive image a verifier.'
                fi
              } > artifacts/pipeline-report.txt
              exit "$errors"
            '''
          }
        }

        catchError(buildResult: 'FAILURE', stageResult: 'FAILURE',
                   message: 'Le nettoyage Docker du build a echoue.') {
          sh '''#!/usr/bin/env bash
            set -Eeuo pipefail
            if [[ -f artifacts/version.txt ]]; then
              docker info >/dev/null
              mapfile -t containers < <(
                docker ps -aq --filter "label=ci.taskboard.build=$BUILD_TAG"
              )
              if (( ${#containers[@]} > 0 )); then
                docker rm -f "${containers[@]}" | tee -a artifacts/logs/cleanup.log
              fi
              mapfile -t images < <(
                docker image ls -q --filter "label=ci.taskboard.build=$BUILD_TAG" | sort -u
              )
              if (( ${#images[@]} > 0 )); then
                docker image rm "${images[@]}" | tee -a artifacts/logs/cleanup.log
              fi
            fi
          '''
        }

        catchError(buildResult: 'FAILURE', stageResult: 'FAILURE',
                   message: 'L archivage Jenkins des artefacts a echoue.') {
          archiveArtifacts artifacts: 'artifacts/**', fingerprint: true,
                           allowEmptyArchive: true
        }
      }
    }
    success {
      script {
        def tagName = env.TAG_NAME ?: ''
        if (tagName ==~ /v[0-9]+\.[0-9]+\.[0-9]+/) {
          echo "TAG ${tagName} : BUILD VERSIONNE PASSED"
        } else {
          echo "TAG ${tagName ?: '(absent)'} ignore : format attendu vX.Y.Z"
        }
      }
    }
    failure {
      script {
        echo "TAG ${env.TAG_NAME ?: '(absent)'} : BUILD VERSIONNE FAILED"
      }
    }
  }
}
