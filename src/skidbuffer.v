module skidbuffer #(
    parameter DATASIZE = 32
)(
    input wire [DATASIZE-1:0] s_data,
    output reg s_ready,
    input wire s_valid,

    output reg [DATASIZE-1:0] m_data,
    input wire m_ready,
    output reg m_valid,

    input wire clk,
    input wire rst    
);
    
    reg [DATASIZE-1:0] skid_data;
    reg skid_valid;

    always @(posedge clk) begin

        if (rst) begin
            s_ready <= 1;
            m_valid <= 0;
            skid_valid <= 0;
        end

        else if (m_ready) begin
            s_ready <= 1;
            if (!skid_valid) begin
                if (s_valid && s_ready) begin
                    m_data <= s_data;
                    m_valid <= 1;
                end else begin
                    m_valid <= 0;
                end
            end else begin
                m_data <= skid_data;
                m_valid <= 1;
                skid_valid <= 0;
            end     
        end else begin
            if (s_valid) begin
                s_ready <= 0;
                if (!skid_valid) begin
                    skid_data <= s_data;
                    skid_valid <= 1;
                end
            end
        end
    end


endmodule