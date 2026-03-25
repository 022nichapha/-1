# เริ่มต้นจาก Image Jenkins ที่เราต้องการ
FROM jenkins/jenkins:jdk21

USER root

# Install Docker CLI and Node.js
RUN apt-get update && \
    apt-get install -y apt-transport-https ca-certificates curl gnupg lsb-release && \
    curl -fsSL https://download.docker.com/linux/debian/gpg | gpg --dearmor -o /usr/share/keyrings/docker-archive-keyring.gpg && \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/docker-archive-keyring.gpg] https://download.docker.com/linux/debian $(lsb_release -cs) stable" | tee /etc/apt/sources.list.d/docker.list > /dev/null && \
    apt-get update && \
    apt-get install -y docker-ce-cli && \
    curl -fsSL https://deb.nodesource.com/setup_22.x | bash - && \
    apt-get install -y nodejs && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*

# สร้าง entrypoint script เพื่อแก้สิทธิ์ docker socket ตอน runtime
RUN echo '#!/bin/bash\n\
    DOCKER_SOCK="/var/run/docker.sock"\n\
    if [ -S "$DOCKER_SOCK" ]; then\n\
    DOCKER_GID=$(stat -c "%g" $DOCKER_SOCK)\n\
    if ! getent group $DOCKER_GID > /dev/null 2>&1; then\n\
    groupadd -g $DOCKER_GID docker\n\
    fi\n\
    usermod -aG $DOCKER_GID jenkins\n\
    fi\n\
    exec /usr/bin/tini -- /usr/local/bin/jenkins.sh "$@"' > /usr/local/bin/entrypoint.sh && \
    chmod +x /usr/local/bin/entrypoint.sh

USER jenkins

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"] parameters {
choice(name: 'ACTION', choices: ['Build & Deploy', 'Rollback'], description: 'เลือก Action ที่ต้องการ')
string(name: 'ROLLBACK_TAG', defaultValue: '', description: 'สำหรับ Rollback: ใส่ Image Tag (เช่น Git Hash หรือ dev-123)')
choice(name: 'ROLLBACK_TARGET', choices: ['dev', 'prod'], description: 'สำหรับ Rollback: เลือก Environment')
}

stages {
stage('Checkout') {
when { expression { params.ACTION == 'Build & Deploy' } }
steps {
echo "Checking out code..."
checkout scm
}
}

stage('Install & Test') {
when { expression { params.ACTION == 'Build & Deploy' } }
steps {
echo "Running tests inside a consistent Docker environment..."
script {
docker.image('python:3.13-slim').inside {
sh '''
pip install --no-cache-dir -r requirements.txt
pytest -v --tb=short --junitxml=test-results.xml
'''
}
}
}
post {
always {
junit 'test-results.xml'
}
}
}

stage('Build & Push Docker Image') {
when { expression { params.ACTION == 'Build & Deploy' } }
steps {
script {
def imageTag = (env.BRANCH_NAME == 'main') ? sh(script: 'git rev-parse --short HEAD', returnStdout: true).trim() : "dev-${env.BUILD_NUMBER}"
env.IMAGE_TAG = imageTag

docker.withRegistry('https://index.docker.io/v1/', DOCKER_HUB_CREDENTIALS_ID) {
echo "Building image: ${DOCKER_REPO}:${env.IMAGE_TAG}"
def customImage = docker.build("${DOCKER_REPO}:${env.IMAGE_TAG}")

echo "Pushing images to Docker Hub..."
customImage.push()
if (env.BRANCH_NAME == 'main') {
customImage.push('latest')
}
}
}
}
}

stage('Deploy to DEV (Local Docker)') {
when {
expression { params.ACTION == 'Build & Deploy' }
}
steps {
script {
def deployCmd = """
echo "Deploying container ${DEV_APP_NAME} from latest image..."
docker pull ${DOCKER_REPO}:${env.IMAGE_TAG}
docker stop ${DEV_APP_NAME} || true
docker rm ${DEV_APP_NAME} || true
docker run -d --name ${DEV_APP_NAME} -p ${DEV_HOST_PORT}:5000 ${DOCKER_REPO}:${env.IMAGE_TAG}
docker ps --filter name=${DEV_APP_NAME} --format "table {{.Names}}\\t{{.Image}}\\t{{.Status}}"
"""
sh deployCmd
}
}
}


stage('Approval for Production') {
when {
expression { params.ACTION == 'Build & Deploy' }
}
steps {
timeout(time: 1, unit: 'HOURS') {
input message: "Deploy image tag '${env.IMAGE_TAG}' to PRODUCTION (Local Docker on port ${PROD_HOST_PORT})?"
}
}
}

stage('Deploy to PRODUCTION (Local Docker)') {
when {
expression { params.ACTION == 'Build & Deploy' }
}
steps {
script {
def deployCmd = """
echo "Deploying container ${PROD_APP_NAME} from latest image..."
docker pull ${DOCKER_REPO}:${env.IMAGE_TAG}
docker stop ${PROD_APP_NAME} || true
docker rm ${PROD_APP_NAME} || true
docker run -d --name ${PROD_APP_NAME} -p ${PROD_HOST_PORT}:5000 ${DOCKER_REPO}:${env.IMAGE_TAG}
docker ps --filter name=${PROD_APP_NAME} --format "table {{.Names}}\\t{{.Image}}\\t{{.Status}}"
"""
sh deployCmd
}
}
}


stage('Execute Rollback') {
when { expression { params.ACTION == 'Rollback' } }
steps {
script {
if (params.ROLLBACK_TAG.trim().isEmpty()) {
error "เมื่อเลือก Rollback กรุณาระบุ 'ROLLBACK_TAG'"
}

env.TARGET_APP_NAME  = (params.ROLLBACK_TARGET == 'dev') ? env.DEV_APP_NAME  : env.PROD_APP_NAME
env.TARGET_HOST_PORT = (params.ROLLBACK_TARGET == 'dev') ? env.DEV_HOST_PORT : env.PROD_HOST_PORT
def imageToDeploy = "${DOCKER_REPO}:${params.ROLLBACK_TAG.trim()}"

echo "ROLLING BACK ${params.ROLLBACK_TARGET.toUpperCase()} to image: ${imageToDeploy}"

sh """
docker pull ${imageToDeploy}
docker stop ${env.TARGET_APP_NAME} || true
docker rm ${env.TARGET_APP_NAME} || true
docker run -d --name ${env.TARGET_APP_NAME} -p ${env.TARGET_HOST_PORT}:5000 ${imageToDeploy}
"""
}
}
}

}

// Post actions
post {
always {
script {
if (params.ACTION == 'Build & Deploy') {
echo "Cleaning up Docker images on agent..."
try {
sh """
docker image rm -f ${DOCKER_REPO}:${env.IMAGE_TAG} || true
docker image rm -f ${DOCKER_REPO}:latest || true
"""
} catch (err) {
echo "Could not clean up images, but continuing..."
}
}
echo "Cleaning up workspace..."
cleanWs()
}
}
}
}