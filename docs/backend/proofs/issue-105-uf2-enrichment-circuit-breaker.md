# Minh chứng #105 · UF2_Enrich và circuit breaker

## Circuit breaker

Probe dùng cùng chuỗi lỗi HTTP trên một tracker mới cho `gemini-3.5-flash-lite`. Baseline là `backend@d351182`.

| Trình tự | Baseline | Sau sửa |
| --- | --- | --- |
| `400 INVALID_ARGUMENT` từ schema | `transient`, 1 lỗi, `closed` | `client`, 0 lỗi, `closed`, không retry request này |
| Tiếp theo là `503 UNAVAILABLE` | 2 lỗi, `open` | 1 lỗi, `closed`, các luồng khác vẫn được phép gọi |

Test hồi quy bao phủ `400`, `404`, `422`, việc thả slot half-open, và lỗi `400` do API key sai vẫn được xử lý theo nhánh auth. Khối log ghi HTTP status, provider, model và loại ngoại lệ, giữ nội dung request và credential ở ngoài log.

## Gemini thật

Python 3.12, câu tiếng Việt tổng hợp. Các lượt gọi dùng tài khoản API đã cấu hình và tắt Groq trong phép đo để xác định chính xác đầu ra từ Gemini. Probe baseline gửi schema đầy đủ bằng `generate_content` và nhận HTTP 400 sau **2.692,63 ms** với thông báo schema có quá nhiều trạng thái.

| Phiên | Model | Cấu hình phép đo | Kết quả | Tổng thời gian |
| ---: | --- | --- | --- | ---: |
| 2 | `gemini-3.5-flash-lite` | `enrich_split_sessions`, hard timeout 3 giây | `200`, `tier_1_gemini`, đủ 2/2 khóa từ Gemini | 1.329,92 ms |
| 6 | `gemini-3.5-flash-lite` | `enrich_split_sessions`, hard timeout 25 giây trong probe | `200`, `tier_1_gemini`, đủ 6/6 khóa từ Gemini | 5.140,62 ms |
| 12 | `gemini-3.1-flash-lite` | `enrich_split_sessions`, hard timeout 25 giây trong probe | `200`, `tier_1_gemini`, đủ 12/12 khóa từ Gemini | 4.646,01 ms |

Trong các lượt thử khác, Flash-Lite 3.5 trả `503 high demand` cho lô 12. Workflow trả kết quả Python đúng hợp đồng khi provider lỗi hoặc hết ngân sách. Flash 3.5 và Flash 3.6 chạm deadline trong những lượt thử lô 12. Một probe trực tiếp trên Flash-Lite 3.1 với chỉ dẫn ngắn cũng nhận HTTP 200 và đủ 12 khóa trong 7.891,65 ms.

Runtime dùng hard timeout 3 giây hiện hành. Cấu hình mặc định vẫn đặt `GEMINI_FLASH_MODEL` và `GEMINI_BACKUP_MODEL` cùng là `gemini-3.5-flash-lite`. Kết quả trên xác nhận Flash-Lite 3.1 chấp nhận `MINIMAL` và schema này trong phép thử, ở mức 4,65 giây cho lô 12 phiên.

### Trace đầu vào và bản ghi đầu tiên do Gemini trả về

Mẫu từ ca 12 phiên chạy `enrich_split_sessions`.

```json
{
  "input": {
    "client_session_key": "mang-01",
    "client_step_key": "on-mang",
    "step_title": "Ôn ba chương Mạng máy tính",
    "step_expected_output": "Ghi ý chính về TCP/IP và đối chiếu câu hỏi cuối chương.",
    "step_micro_task_prompt": "Mở tài liệu ở mục TCP/IP.",
    "session_index": 1,
    "total_sessions_in_step": 12,
    "work_minutes": 25
  },
  "output": {
    "client_session_key": "mang-01",
    "title": "Ôn Mạng máy tính (Phần 1/12)",
    "session_goal": "Đọc hiểu khái niệm cơ bản chương 1 và cấu trúc mô hình OSI.",
    "expected_output": "Nắm vững 7 tầng của mô hình OSI.",
    "micro_task_text": "Mở tài liệu ở mục TCP/IP."
  }
}
```

## Kiểm tra tự động

- `ruff check app tests`, `ty check app` và `python -m scripts.export_w4_contracts --check` đều đạt.
- 105 test và 48 subtest đạt khi chạy `test_issue105_gemini_enrichment.py`, `test_ai_service.py`, `test_uf2_layer3_layer4.py`, `test_uf2_fixes_and_risks.py` và `test_issue96_uf2_decomposition_reuse.py`.
- Test bắt cấu hình thực tế truyền vào Gemini, kiểm tra khóa `title` của phiên còn trong wire schema và xác nhận Pydantic vẫn từ chối chuỗi quá dài, trường lạ và khóa phiên bị trùng. Test đối chiếu schema phân rã UF2 giữ nguyên.
