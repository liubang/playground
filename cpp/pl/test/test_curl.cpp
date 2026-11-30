#include <arpa/inet.h>
#include <cstdint>
#include <cstring>
#include <curl/curl.h>
#include <iostream>
#include <netinet/in.h>
#include <string>
#include <sys/socket.h>
#include <thread>
#include <unistd.h>

namespace {

constexpr char kResponseBody[] = "ok";
constexpr char kHttpResponse[] = "HTTP/1.1 200 OK\r\n"
                                 "Content-Length: 2\r\n"
                                 "Connection: close\r\n"
                                 "\r\n"
                                 "ok";

int StartServer(uint16_t& port) {
    int server_fd = socket(AF_INET, SOCK_STREAM, 0);
    if (server_fd < 0) {
        return -1;
    }

    int reuse = 1;
    setsockopt(server_fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));

    sockaddr_in address{};
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    address.sin_port = 0;
    if (bind(server_fd, reinterpret_cast<sockaddr*>(&address), sizeof(address)) != 0 ||
        listen(server_fd, 1) != 0) {
        close(server_fd);
        return -1;
    }

    socklen_t address_size = sizeof(address);
    if (getsockname(server_fd, reinterpret_cast<sockaddr*>(&address), &address_size) != 0) {
        close(server_fd);
        return -1;
    }
    port = ntohs(address.sin_port);
    return server_fd;
}

void ServeOneRequest(int server_fd) {
    fd_set read_fds;
    FD_ZERO(&read_fds);
    FD_SET(server_fd, &read_fds);
    timeval timeout{5, 0};
    if (select(server_fd + 1, &read_fds, nullptr, nullptr, &timeout) <= 0) {
        close(server_fd);
        return;
    }

    int client_fd = accept(server_fd, nullptr, nullptr);
    if (client_fd >= 0) {
        char request[4096];
        (void)recv(client_fd, request, sizeof(request), 0);

        size_t sent = 0;
        constexpr size_t response_size = sizeof(kHttpResponse) - 1;
        while (sent < response_size) {
            ssize_t written = send(client_fd, kHttpResponse + sent, response_size - sent, 0);
            if (written <= 0) {
                break;
            }
            sent += static_cast<size_t>(written);
        }
        close(client_fd);
    }
    close(server_fd);
}

size_t AppendBody(char* data, size_t size, size_t count, void* userdata) {
    auto* body = static_cast<std::string*>(userdata);
    body->append(data, size * count);
    return size * count;
}

} // namespace

int main() {
    uint16_t port = 0;
    int server_fd = StartServer(port);
    if (server_fd < 0) {
        std::cerr << "Failed to start local HTTP server\n";
        return 1;
    }

    std::thread server([server_fd] { ServeOneRequest(server_fd); });

    if (curl_global_init(CURL_GLOBAL_DEFAULT) != CURLE_OK) {
        std::cerr << "Failed to initialize CURL globally\n";
        server.join();
        return 1;
    }

    CURL* curl = curl_easy_init();
    if (curl == nullptr) {
        std::cerr << "Failed to initialize CURL\n";
        curl_global_cleanup();
        server.join();
        return 1;
    }

    std::string url = "http://127.0.0.1:" + std::to_string(port) + "/echo";
    std::string body;
    struct curl_slist* headers = curl_slist_append(nullptr, "Content-Type: application/json");

    curl_easy_setopt(curl, CURLOPT_URL, url.c_str());
    curl_easy_setopt(curl, CURLOPT_POST, 1L);
    curl_easy_setopt(curl, CURLOPT_POSTFIELDS, "{}");
    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, headers);
    curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, AppendBody);
    curl_easy_setopt(curl, CURLOPT_WRITEDATA, &body);
    curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT_MS, 2000L);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT_MS, 5000L);
    curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);

    CURLcode result = curl_easy_perform(curl);
    long response_code = 0;
    curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &response_code);

    curl_slist_free_all(headers);
    curl_easy_cleanup(curl);
    curl_global_cleanup();
    server.join();

    if (result != CURLE_OK) {
        std::cerr << "CURL Error: " << curl_easy_strerror(result) << "\n";
        return 1;
    }
    if (response_code != 200 || body != kResponseBody) {
        std::cerr << "Unexpected response: HTTP " << response_code << " body=" << body << "\n";
        return 1;
    }
    return 0;
}
