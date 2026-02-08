build:
    docker build -t alpine-bananapi-m5 .

run: build clean
    docker run --rm \
        -v "$(pwd)/output:/build/output" \
        -v "$(pwd)/work:/build/work" \
        alpine-bananapi-m5

clean:
    rm -rf output work
