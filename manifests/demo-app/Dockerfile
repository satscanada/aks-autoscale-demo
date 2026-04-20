FROM gcr.io/distroless/nodejs22-debian13:nonroot
WORKDIR /app
COPY package*.json ./
COPY node_modules ./node_modules
COPY package.json ./
COPY app.js .
EXPOSE 3000
CMD ["app.js"]
