#!/bin/bash

echo "=== 安装 AWS CLI v2 ==="

curl "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o "awscliv2.zip"
sudo apt install -y unzip
unzip awscliv2.zip
sudo ./aws/install
rm awscliv2.zip
rm -rf aws

echo "=== AWS CLI 安装完成 ==="
aws --version

echo ""
echo "=== 配置 AWS 凭证（临时用于列出区域） ==="

read -p "请输入 AWS Access Key ID: " AWS_ACCESS_KEY_ID
read -s -p "请输入 AWS Secret Access Key: " AWS_SECRET_ACCESS_KEY
echo ""

# 临时注入环境变量（不写入文件）
export AWS_ACCESS_KEY_ID
export AWS_SECRET_ACCESS_KEY

echo ""
echo "=== 正在从 AWS 获取所有可用区域 ==="

# 获取区域列表（不需要 default region）
regions_raw=$(aws ec2 describe-regions --region us-east-1 --query "Regions[].RegionName" --output text)

if [ $? -ne 0 ]; then
    echo "无法获取区域列表，请检查 Access Key 是否正确。"
    exit 1
fi

# 转换为数组
regions=($regions_raw)

echo ""
echo "=== 请选择默认区域（输入编号） ==="

for i in "${!regions[@]}"; do
    printf "%2d) %s\n" "$i" "${regions[$i]}"
done

read -p "请输入区域编号: " region_index

if ! [[ "$region_index" =~ ^[0-9]+$ ]] || [ "$region_index" -ge "${#regions[@]}" ]; then
    echo "无效编号，退出。"
    exit 1
fi

AWS_DEFAULT_REGION=${regions[$region_index]}

echo ""
echo "你选择的区域是：$AWS_DEFAULT_REGION"

# 写入 ~/.aws 文件
mkdir -p ~/.aws

cat > ~/.aws/credentials <<EOF
[default]
aws_access_key_id = $AWS_ACCESS_KEY_ID
aws_secret_access_key = $AWS_SECRET_ACCESS_KEY
EOF

cat > ~/.aws/config <<EOF
[default]
region = $AWS_DEFAULT_REGION
output = json
EOF

echo 'export PATH=$PATH:~/awscli/bin' >> ~/.bashrc
echo ""
echo "=== 配置完成！=== "
echo "凭证文件位置：~/.aws/credentials"
echo "配置文件位置：~/.aws/config"
echo ""
echo "你现在可以直接运行 AWS CLI，例如："
echo "  aws s3 ls"
